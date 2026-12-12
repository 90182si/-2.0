class_name SWBuildLayerSystem extends SWLayerSystem

#跨场景会话：电路结构改动要记进去，机器人场景回来看它决定「先停节拍、重载最新电路」
const SESSION := preload("res://data/session/sw_session.gd")
#电路复制/粘贴的结构化剪贴板编解码（headless 不重扫全局类缓存，新脚本一律 preload）
const SWCircuitClipboard := preload("res://circuit/sw_circuit_clipboard.gd")
#电路文件管理器：把当前建筑表在内存里编译成实体能跑的 bundle（分屏即时同步用）
const CIR_MANAGER := preload("res://circuit/sw_circuit_manager.gd")

#左键点到接口元件（外部输入/输出）：请求 HUD 打开名称编辑面板
signal edit_build_requested(build:SWBuildItemDefine)
#开关/按钮的**电平**变了（不是结构改动）。分屏壳据此标记「退出时要带上新电平导出」，
#但不打「电路已修改」标记：拨开关不该把机器人停住
signal source_state_changed

var build_manager:SWBuildManager = null
var circuit_control:SWCircuitControl = null

#手持系统引用
var _hold_system:SWHoldLayerSystem = null
#选中的建筑物数组
var _selected_builds:Dictionary[SWBuildItemDefine,bool] = {}
#按住右键擦除期间暂存的被擦除建筑物，右键释放时统一更新电路
var _pendingRemovedBuilds:Dictionary[SWBuildItemDefine,bool] = {}
#按住左键放置期间暂存的新放置建筑物，左键释放时统一更新电路
var _pendingPlacedBuilds:Dictionary[SWBuildItemDefine,bool] = {}
#replace 作业（Ctrl 覆盖 / 相交换桥梁）拆下来的旧元件：先攒着，本批放完再统一做电路善后
var _pendingReplacedBuilds:Dictionary[SWBuildItemDefine,bool] = {}
#鼠标按下的位置
var _pressed_button_pos:Vector2i = Vector2i(-9999, -9999)

func _init() -> void:
	system_name = &"core.layer.build"
	run_order = SWDefine.ORDER_LAYER_BUILD
	build_manager = SWBuildManager.new()
	circuit_control = SWCircuitControl.new()
	circuit_control.setBuildManager(build_manager)

func _get_view() -> SWBuildLayer:
	return view as SWBuildLayer

func attach_view(v:SWLayer) -> void:
	super.attach_view(v)
	var build_layer := v as SWBuildLayer
	if build_layer != null:
		build_layer.attach_build_manager(build_manager)
		
#region 实时操作地图（放置、删除、框选）
#tag buildLayer放置元件
# 只登记放置任务：克隆与入图都交给分片循环，一次落笔放下上万建筑会卡住整帧。
# 同一位置的连续落笔会排成多个任务，进度条按所有任务的总建筑数合并计算。
# replace = 这一批落点上有元件的先拆掉再放（Ctrl 覆盖、电线相交换桥梁都走这条路）
func on_hold_idle_builds(builds:Array[SWBuildItemDefine],positions:Array,replace:bool = false) -> void:
	var v := _get_view()
	if v == null or builds.is_empty() or positions.is_empty():
		return
	if not can_place():
		return
	_place_jobs.append({
		"builds": builds.duplicate(),
		"positions": positions.duplicate(),
		"pos_i": 0,
		"build_i": 0,
		"replace": replace,
	})
	_place_total += builds.size() * positions.size()
	if not _place_running:
		_run_place_loop()
		
#tag buildLayer删除元件
func on_hold_remove_builds(positions:Array[Vector2i]) -> void:
	var v := _get_view()
	if v == null:
		return
	var grid_positions:Array[Vector2i] = []
	grid_positions.assign(positions)
	if _selected_builds.size() != 0:
		var notifyChunkPosArr = getNotifyChunkPosArr(_selected_builds.keys())
		for build in _selected_builds:
			if not build:
				continue
			build_manager.setBuildState(build,SWDefine.BuildState.IDLE)
			#build_manager.setBuildDirty(build,true)
		v.sw_draw_manager.updataChunks(notifyChunkPosArr)
		_selected_builds.clear()
		return
	var builds := build_manager.getBuilds(positions)
	if builds.is_empty():
		return
	#按住右键期间只做视觉删除并记账，电路更新延迟到右键释放时统一执行
	build_manager.setBuildsState(builds,SWDefine.BuildState.TO_BE_REMOVED)
	for build in builds:
		if _selected_builds.has(build):
			_selected_builds.erase(build)
		_pendingRemovedBuilds[build] = true
	build_manager.delBuilds(builds)
	var notifyChunkPosArr = getNotifyChunkPosArr(builds)
	v.sw_draw_manager.updataChunks(notifyChunkPosArr)

#tag buildLayer连续放置元件结束
# 放置本身已由分片循环陆续完成，这里只保证电路求值循环在跑
func on_place_drag_ended() -> void:
	if _pendingPlacedBuilds.is_empty():
		return
	if not _place_running:
		_run_place_loop()

# 连续放置是否仍按住左键：按住期间放置循环只建不求，松手后才求解（防边刷边求解卡顿）
func _is_place_drag_held() -> bool:
	return _hold_system != null and _hold_system.is_place_drag_active()

#tag buildLayer连续删除元件结束
func on_erase_drag_ended() -> void:
	if _get_view() == null:
		return
	if _pendingRemovedBuilds.is_empty():
		return
	var removedBuilds:Array[SWBuildItemDefine] = _pendingRemovedBuilds.keys()
	_pendingRemovedBuilds.clear()
	# 统一善后：重建电路 + 清时钟注册（与 _do_cut / _do_delete_selected 走同一条路径，
	# 避免某些删除方式漏掉电路更新，导致地图上已经没了的电路还在跑）；
	# 区块刷新也交给善后入口（大批量时要等它先抹掉画面再分帧重建）
	_start_remove_followup(removedBuilds, getNotifyChunkPosArr(removedBuilds))

#tag 拖拽开始
func on_drag_started() -> void:
	pass
	
#tag 拖拽结束
func on_drag_ended() -> void:
	pass
	
#tag 框选元件
func on_select_by_rect(rect:Rect2) -> void:
	var v := _get_view()
	if v == null:
		return
	var changed:Array[SWBuildItemDefine] = []
	for build in build_manager.getBuildsByRect(rect):
		if _selected_builds.has(build):
			continue   # 已经选中：底色没变，别重复打脏
		# 已标待删除（分帧删除进行中，建筑还在表里）：选中它没有意义，
		# 而且之后又会被 Delete 一次
		if build.bIsToBeRemoved():
			continue
		_selected_builds[build] = true
		build_manager.setBuildState(build,SWDefine.BuildState.SELECTED)
		changed.append(build)
	if changed.is_empty():
		return
	#只改底色：走增量颜色补丁，不整块重建（整块重建一次要 ~1.8s）
	#选中高亮不是电路状态：LOD 冻结颜色的档位也要立刻写进去
	v.sw_draw_manager.updataChunks(getChunkPosArrOf(changed), changed, {}, 250000, true)
	
#tag 取消框选元件
func on_deselect_by_rect(rect:Rect2) -> void:
	var v := _get_view()
	if v == null:
		return
	var changed:Array[SWBuildItemDefine] = []
	for build in build_manager.getBuildsByRect(rect):
		if not _selected_builds.has(build):
			continue
		_selected_builds.erase(build)
		build_manager.setBuildState(build,SWDefine.BuildState.IDLE)
		changed.append(build)
	if changed.is_empty():
		return
	v.sw_draw_manager.updataChunks(getChunkPosArrOf(changed), changed, {}, 250000, true)
#endregion

#region 内部函数
#tag buildLayer根据建筑物坐标获取区块坐标（不打脏渲染部件）
func getChunkPosArrOf(builds:Array[SWBuildItemDefine]) -> Array[Vector2i]:
	var chunkPosMap:Dictionary[Vector2i,bool] = {}
	for build in builds:
		if not build:
			continue
		chunkPosMap[SWCommon.GetChunkPos(build.buildAxisPos)] = true
	return chunkPosMap.keys()

#tag buildLayer根据建筑物坐标获取区块坐标
func getNotifyChunkPosArr(builds:Array[SWBuildItemDefine],geomDirty:bool = true) -> Array[Vector2i]:
	var chunkPosMap:Dictionary[Vector2i,bool] = {}
	for build in builds:
		if not build:
			continue
		if geomDirty:
			build.markRenderPartsDirty()
		else:
			build.markColorDirty()
		var chunkPos = SWCommon.GetChunkPos(build.buildAxisPos)
		chunkPosMap[chunkPos] = true
	return chunkPosMap.keys()

#信号传播后的重绘区块（不消费脏 net，供测试/统计使用）
func getSignalChangedChunkPosArr(changedBuilds:Array[SWBuildItemDefine]) -> Array[Vector2i]:
	var chunkPosMap:Dictionary[Vector2i,bool] = {}
	for cp:Vector2i in circuit_control.takeDirtyChunks():
		chunkPosMap[cp] = true
	for build in changedBuilds:
		if build == null:
			continue
		build.markColorDirty()
		chunkPosMap[SWCommon.GetChunkPos(build.buildAxisPos)] = true
	return chunkPosMap.keys()

#信号变化后的统一刷新入口（纹理化）：翻转的 net 电平写进信号纹理，
#不再逐建筑打脏/回写实例缓冲（tick 60Hz 下实例上传量降为 0，只剩脏帧 64KB 纹理上传）。
#一帧内多次调用共享一次 texture.update（SWSignalTexture 内部标脏，每帧最多一次 flush）。
#返回本次实际写入的 net 数（供性能统计；语义从「区块数」变为「net 数」）
func refresh_signal_chunks(changedBuilds:Array[SWBuildItemDefine]) -> int:
	var tex:SWSignalTexture = SWSignalTexture.instance
	var nets:Dictionary = circuit_control.takeDirtyNets()
	if tex == null:
		return 0
	# 帧槽（LED/寄存器/非门/按钮亮灭）也可能独立标脏：nets 为空但纹理脏时也要 flush。
	# GPU LED resolve 下灯泡每帧都要重算（GPU 端不做「变化才刷」），led_pending 也算待刷。
	# 表同步必须放在早退判断之前：表里没灯泡时 led_pending 为假，早退会把「重建表」卡住。
	if tex.has_led_pass():
		circuit_control.sync_led_gpu_table()
	if nets.is_empty() and not tex.is_dirty() and not tex.led_pending():
		return 0
	var count:int = 0
	for net in nets:
		if net == null or net.netId < 0:
			continue
		if net.curSignal != net.paintedSignal:
			tex.set_level(net.netId, net.curSignal == SWDefine.CircuitSignal.HIGH)
			net.paintedSignal = net.curSignal
			count += 1
	tex.flush()
	return count

#tag buildLayer获取选中元件中心点置
func _getSelectedBuildCenter() -> Vector2i:
	if _selected_builds.size() == 0:
		return Vector2i.ZERO
	var minPos := Vector2i(999999, 999999)
	var maxPos := Vector2i(-999999, -999999)
	for build in _selected_builds:
		var pos = build.buildAxisPos
		minPos.x = min(minPos.x, pos.x)
		minPos.y = min(minPos.y, pos.y)
		maxPos.x = max(maxPos.x, pos.x)
		maxPos.y = max(maxPos.y, pos.y)
	var center = (minPos + maxPos) / 2
	var gs = Vector2(SWDefine.GRID_SIZE)
	return Vector2i((Vector2(center) / gs).floor() * gs)

#endregion

#region 复制/剪切准备与放置任务（主线程分帧）
# 单片的处理预算（微秒）：每片做完就让出一帧，让渲染、输入与进度条跟上。
# 克隆建筑与电路重建都是纯主线程活（全局 id、组件、绘制缓冲都不是线程安全的）
const JOB_SLICE_USEC:int = 5000
# 放置后的电路重建预算：比读档（50ms）小一个量级，交互期间要保住手感
const JOB_CIRCUIT_BUDGET_USEC:int = 6000
const JOB_CIRCUIT_STEP:int = 8
# 任务超过这个时长才弹进度条，小批量复制不会闪一下
const JOB_UI_DELAY_MSEC:int = 120
# 一次删除超过这个数才转「分帧善后」：全删几十个元件时同步跑完，
# 等一帧反而让 Delete 键像是没反应
const BULK_REMOVE_THRESHOLD:int = 2048
# 取重建种子时每次进函数的建筑数（粒度与电路重建的 STAGED_STEP 同量级）
const JOB_REMOVE_STEP:int = 256
# 分帧删除时每批喂给 delBuilds 的建筑数：一批约 6~7ms，能守住 JOB_SLICE_USEC
const JOB_REMOVE_DEL_STEP:int = 1024

var _hud_view:SWHudLayer = null
#复制/剪切准备进行中：克隆建筑与手持区块构建都算
var _clipboard_busy:bool = false
#剪贴板要带走的电路状态（开关按下、寄存器锁存、时钟相位）：键 = 手持克隆。
#克隆是预览建筑、不建电路组件，状态只能挂在旁边，放置时按克隆取回
var _clip_states:Dictionary[SWBuildItemDefine,Dictionary] = {}
#待执行的放置任务队列，每项 = 一个锚点批次
var _place_jobs:Array[Dictionary] = []
var _place_running:bool = false
#进度条口径：总建筑数 / 已入图数 / 已求值数（求值按 100% 进度补满另一半）
var _place_total:int = 0
var _place_created:int = 0
var _place_evaluated:int = 0
var _job_start_msec:int = 0
var _job_last_pct:float = 0.0
#清空世界时自增：正在 await 的任务发现代数变了就自行退出
var _job_epoch:int = 0
#删除善后（重建电路 + 清时钟）分帧进行中：期间挡掉新的增删 / 复制 / 读存
var _remove_busy:bool = false

#tag 放置是否允许（复制准备 / 删除善后期间禁止；放置任务进行中允许继续放置）
func can_place() -> bool:
	return not _clipboard_busy and not _remove_busy

#tag 擦除是否允许（后台任务期间禁止：会打断分阶段的电路重建）
func can_erase() -> bool:
	return not _clipboard_busy and not _place_running and not _remove_busy

#tag 复制/剪切/粘贴是否允许
func can_edit_clipboard() -> bool:
	return not _clipboard_busy and not _place_running and not _remove_busy

func is_clipboard_busy() -> bool:
	return _clipboard_busy

func is_job_running() -> bool:
	return _clipboard_busy or _place_running or _remove_busy

func set_hud_view(hud:SWHudLayer) -> void:
	_hud_view = hud
	if hud == null:
		return
	#名称面板的两条操作必须落回建筑层：改名要重排同方向编号、旋转要换方向组重编号，
	#两者都会改网表的接口名，所以还得重建电路。HUD 自己只改字段的话，
	#同一方向的第二个接口会一直叫 output_south_0（玩家看到的「自动编名称失效」）
	var cb_name := Callable(self, "apply_port_name")
	if hud.has_signal("io_name_changed") and not hud.is_connected("io_name_changed", cb_name):
		hud.connect("io_name_changed", cb_name)
	var cb_rot := Callable(self, "_on_hud_rotate_requested")
	if hud.has_signal("io_rotate_requested") and not hud.is_connected("io_rotate_requested", cb_rot):
		hud.connect("io_rotate_requested", cb_rot)

func _on_hud_rotate_requested(build:SWBuildItemDefine) -> void:
	rotate_port(build)

# 任务进行中又收到保存/加载请求：直接把提示写进进度条
func notify_job_busy(text:String) -> void:
	if _hud_view != null:
		_hud_view.show_job_progress(text, _job_last_pct)

# 进度条只在任务真的慢到看得见时才出现
func _job_report(text:String, pct:float) -> void:
	_job_last_pct = pct
	if _hud_view == null:
		return
	if not _hud_view.is_job_progress_visible() and Time.get_ticks_msec() - _job_start_msec < JOB_UI_DELAY_MSEC:
		return
	_hud_view.show_job_progress(text, pct)

func _job_hide() -> void:
	_job_last_pct = 0.0
	if _hud_view != null:
		_hud_view.hide_job_progress()

# 复制/剪切准备：分帧建好「手持本体 + 阴影占位」两份克隆，全部构建完成后再显示。
# 准备期间手持不可见，复制/剪切/放置都被闸门挡住。
func _start_clipboard_job(builds:Array[SWBuildItemDefine], center:Vector2i) -> void:
	var v := _get_view()
	if v == null or _hold_system == null:
		return
	#状态在源建筑还在（剪切也已读过一遍）时取一次，后续只按克隆取用
	_clip_states.clear()
	var states:Array[Dictionary] = []
	states.resize(builds.size())
	for k in builds.size():
		states[k] = builds[k].save_state()
	var tree:SceneTree = v.get_tree()
	if tree == null:
		for k in builds.size():
			if not states[k].is_empty():
				_clip_states[builds[k]] = states[k]
		#无场景树（纯逻辑测试）：退回一次建完
		_hold_system.set_hold_builds(builds, center)
		return
	_clipboard_busy = true
	_job_start_msec = Time.get_ticks_msec()
	var epoch:int = _job_epoch
	_hold_system.clear_hold_for_prepare()
	var shadow_define := _hold_system.get_hold_shadow_define()
	var draw_data := SWDrawData.new()
	var shadow_data := SWDrawData.new()
	var total:int = builds.size()
	var i:int = 0
	while i < total:
		var t0:int = Time.get_ticks_usec()
		while i < total:
			var src:SWBuildItemDefine = builds[i]
			var rel_pos:Vector2i = src.buildAxisPos - center
			#预览克隆不建电路组件：手持建筑完全不参与电路
			var clone := SWDefine.SWBuildCreator(rel_pos, src.buildDefine, src.rotation, true)
			draw_data.mapDatas.append(clone)
			if not states[i].is_empty():
				_clip_states[clone] = states[i]
				_apply_preview_state(clone, states[i])
			if shadow_define != null:
				shadow_data.mapDatas.append(SWDefine.SWBuildCreator(rel_pos, shadow_define, src.rotation, true))
			i += 1
			if Time.get_ticks_usec() - t0 >= JOB_SLICE_USEC:
				break
		_job_report("准备复制 %d/%d" % [i, total], 0.7 * float(i) / float(total))
		if i < total:
			await tree.process_frame
			if epoch != _job_epoch:
				return
	#先把区块挂上去但不显示，构建完成后统一上屏
	_hold_system.install_prepared_hold(draw_data, shadow_data, false)
	var pending0:int = maxi(_hold_system.get_hold_pending_count(), 1)
	while not _hold_system.is_hold_render_idle():
		var left:int = _hold_system.get_hold_pending_count()
		_job_report("构建手持预览 %d/%d" % [maxi(pending0 - left, 0), pending0],
			0.7 + 0.3 * clampf(1.0 - float(left) / float(pending0), 0.0, 1.0))
		await tree.process_frame
		if epoch != _job_epoch:
			return
	_hold_system.set_hold_visible(true)
	_clipboard_busy = false
	_job_hide()

#手持克隆不建电路组件，静态状态只能体现在贴图帧上（按下的开关、锁存为高的寄存器）
func _apply_preview_state(clone:SWBuildItemDefine, state:Dictionary) -> void:
	var on:bool
	if state.has("q"):
		on = int(state["q"]) == int(SWDefine.CircuitSignal.HIGH)
	elif clone is SWBuildButton:
		on = state.get("pressed", false)
	else:
		return
	var tex:AtlasTexture = clone.buildDefine.atlasTextureOn if on else clone.buildDefine.atlasTextureOff
	clone.getRenderableCompoent().drawRect = tex.region

# 放置循环：先把任务队列里的建筑分片建出来，再对这批建筑做分阶段电路求值。
# 求值期间可以继续放置（新任务排在队列里），循环会自动接着跑。
func _run_place_loop() -> void:
	var v := _get_view()
	if v == null or _place_running:
		return
	var tree:SceneTree = v.get_tree()
	if tree == null:
		_flush_place_jobs_sync()
		return
	_place_running = true
	_job_start_msec = Time.get_ticks_msec()
	var epoch:int = _job_epoch
	while true:
		while not _place_jobs.is_empty():
			await _run_place_slice(tree)
			if epoch != _job_epoch:
				return
		# 连续放置按住期间只建建筑、不求解：边刷边求解会卡住整帧。
		# 拆旧善后与求值都攒到松手（on_place_drag_ended）后统一跑一次。
		if _is_place_drag_held():
			await tree.process_frame
			if epoch != _job_epoch:
				return
			continue
		#拆下来的旧元件先做电路善后（拆电路 + 清时钟注册 + 刷区块），再对新元件求值
		await _flush_replaced_removed(tree)
		if epoch != _job_epoch:
			return
		if _pendingPlacedBuilds.is_empty():
			break
		var batch:Array[SWBuildItemDefine] = _pendingPlacedBuilds.keys()
		_pendingPlacedBuilds.clear()
		await _eval_placed_batch(batch, tree)
		if epoch != _job_epoch:
			return
	_place_running = false
	_place_total = 0
	_place_created = 0
	_place_evaluated = 0
	_job_hide()

# 一片放置：按 JOB_SLICE_USEC 建建筑并入图，剩余的留到下一帧
func _run_place_slice(tree:SceneTree) -> void:
	var v := _get_view()
	if v == null:
		_place_jobs.clear()
		return
	var started:int = Time.get_ticks_usec()
	var created:Array[SWBuildItemDefine] = []
	var budget_out:bool = false
	while not _place_jobs.is_empty() and not budget_out:
		var job:Dictionary = _place_jobs[0]
		var builds:Array = job["builds"]
		var positions:Array = job["positions"]
		var pos_i:int = job["pos_i"]
		var build_i:int = job["build_i"]
		while pos_i < positions.size() and not budget_out:
			var grid_pos:Vector2i = SWCommon.GetGridPos(positions[pos_i])
			while build_i < builds.size():
				var tmpl:SWBuildItemDefine = builds[build_i]
				var new_build := SWDefine.SWBuildCreator(tmpl.buildAxisPos + grid_pos, tmpl.buildDefine, tmpl.rotation)
				if _clip_states.has(tmpl):
					new_build.load_state(_clip_states[tmpl])
				if job.get("replace", false):
					_remove_for_replace(new_build.buildAxisPos)
				if build_manager.addBuild(new_build):
					created.append(new_build)
					_pendingPlacedBuilds[new_build] = true
				build_i += 1
				_place_created += 1
				if Time.get_ticks_usec() - started >= JOB_SLICE_USEC:
					budget_out = true
					break
			if build_i >= builds.size():
				build_i = 0
				pos_i += 1
			job["pos_i"] = pos_i
			job["build_i"] = build_i
		if pos_i >= positions.size():
			_place_jobs.pop_front()
	if not created.is_empty():
		v.refresh_builds(created)
	_report_place_progress("放置 %d/%d" % [_place_created, _place_total])
	if not _place_jobs.is_empty():
		await tree.process_frame

# replace 作业：落点这一格已经有元件就先拆下来（一格一建筑，不拆 addBuild 直接失败）。
# 拆下来的旧元件不马上重建电路，只先记账：分片循环可能跨好几帧，逐格重建会把同一批
# 邻居重算十几遍；本批新件全部入图后再统一善后一次
func _remove_for_replace(axis_pos:Vector2i) -> void:
	var old:SWBuildItemDefine = build_manager.getBuild(axis_pos)
	if old == null:
		return
	build_manager.setBuildState(old,SWDefine.BuildState.TO_BE_REMOVED)
	var olds:Array[SWBuildItemDefine] = [old]
	build_manager.delBuilds(olds)
	_pendingReplacedBuilds[old] = true

# 把拆下来的旧元件走一遍删除善后（与擦除释放走同一条路径：重建电路 + 清时钟注册）。
# 有场景树时走分帧版：Ctrl 覆盖一笔可能拆掉几十格，而电线把全图连成一片，
# find1 会扩到整张电路——同步重建就是用户看到的「按住 Ctrl 放电线卡死」。
# 无树（纯逻辑测试）才回退同步版。
func _flush_replaced_removed(tree:SceneTree = null) -> void:
	if _pendingReplacedBuilds.is_empty():
		return
	var v := _get_view()
	var gone:Array[SWBuildItemDefine] = _pendingReplacedBuilds.keys()
	_pendingReplacedBuilds.clear()
	var notifyChunkPosArr:Array = getNotifyChunkPosArr(gone)
	if tree != null and circuit_control != null:
		var seeds:Array[SWBuildItemDefine] = circuit_control.collectRemoveSeeds(gone)
		var affected:Array[SWBuildItemDefine] = await circuit_control.updateBuildCircuitStaged(
			seeds, tree, func(_s:int, _p:float) -> void: pass,
			JOB_CIRCUIT_BUDGET_USEC, JOB_CIRCUIT_STEP)
		circuit_control.dropCircuits(circuit_control.detachRemoved(gone))
		_append_affected_chunks(affected, notifyChunkPosArr)
		_cleanup_clocks_after_removed(gone)
		_mark_circuit_edited()
	else:
		_notify_circuit_after_removed(gone, notifyChunkPosArr)
	if v != null:
		v.sw_draw_manager.updataChunks(notifyChunkPosArr)

# 对一批已入图的建筑分阶段重建电路；求值阶段按 0..8 折算成批次内进度
func _eval_placed_batch(batch:Array[SWBuildItemDefine], tree:SceneTree) -> void:
	var eval_base:int = _place_evaluated
	var size:int = batch.size()
	var on_stage := func(stage:int, p:float) -> void:
		var frac:float = (float(stage) + clampf(p, 0.0, 1.0)) / 9.0
		_place_evaluated = eval_base + int(frac * float(size))
		_report_place_progress("求解电路 %d/%d" % [_place_evaluated, _place_total])
	var affected:Array[SWBuildItemDefine] = []
	if circuit_control:
		affected = await circuit_control.updateBuildCircuitStaged(
			batch, tree, on_stage, JOB_CIRCUIT_BUDGET_USEC, JOB_CIRCUIT_STEP)
	_place_evaluated = eval_base + size
	var notify_builds:Array[SWBuildItemDefine] = batch.duplicate()
	notify_builds.append_array(affected)
	var chunk_pos_arr = getNotifyChunkPosArr(notify_builds)
	var v := _get_view()
	if v != null:
		v.sw_draw_manager.updataChunks(chunk_pos_arr)
	for build in notify_builds:
		if build is SWBuildClockSiggen:
			addClockBuild(build)
		else:
			_register_io_port(build)
	#新放的接口按「同方向 + 放置顺序」重排序号（output_south_0/_1…）：_sub_init 只会给 _0
	_reassign_port_names()
	#放完就是改过结构了：机器人场景回来要按最新电路重绑
	_mark_circuit_edited()
	_report_place_progress("求解电路 %d/%d" % [_place_evaluated, _place_total])

# 进度条口径：入图与求值各占一半；任务中途追加时分母变大，进度会略微回退，符合「合并所有任务」
func _report_place_progress(text:String) -> void:
	if _place_total <= 0:
		return
	var done:int = _place_created + _place_evaluated
	_job_report(text, clampf(float(done) / float(_place_total * 2), 0.0, 1.0))

# 无场景树（纯逻辑测试）时的同步回退：一次放完并立即求值，与旧行为一致
func _flush_place_jobs_sync() -> void:
	var v := _get_view()
	var created:Array[SWBuildItemDefine] = []
	for job:Dictionary in _place_jobs:
		var builds:Array = job["builds"]
		var positions:Array = job["positions"]
		for pos in positions:
			var grid_pos:Vector2i = SWCommon.GetGridPos(pos)
			for tmpl:SWBuildItemDefine in builds:
				var new_build := SWDefine.SWBuildCreator(tmpl.buildAxisPos + grid_pos, tmpl.buildDefine, tmpl.rotation)
				if _clip_states.has(tmpl):
					new_build.load_state(_clip_states[tmpl])
				if job.get("replace", false):
					_remove_for_replace(new_build.buildAxisPos)
				if build_manager.addBuild(new_build):
					created.append(new_build)
					_pendingPlacedBuilds[new_build] = true
	_place_jobs.clear()
	_place_total = 0
	_place_created = 0
	_place_evaluated = 0
	if not created.is_empty() and v != null:
		v.refresh_builds(created)
	_flush_replaced_removed()
	if _pendingPlacedBuilds.is_empty():
		return
	var placed:Array[SWBuildItemDefine] = _pendingPlacedBuilds.keys()
	_pendingPlacedBuilds.clear()
	var notify_builds:Array[SWBuildItemDefine] = placed.duplicate()
	if circuit_control:
		notify_builds.append_array(circuit_control.updateBuildCircuit(placed))
	var chunk_pos_arr = getNotifyChunkPosArr(notify_builds)
	if v != null:
		v.sw_draw_manager.updataChunks(chunk_pos_arr)
	for build in notify_builds:
		if build is SWBuildClockSiggen:
			addClockBuild(build)
		else:
			_register_io_port(build)
	_reassign_port_names()
	_mark_circuit_edited()
#endregion

#region 外部调用操作地图
#tag 设置手持系统
func set_hold_system(hold_sys:SWHoldLayerSystem) -> void:
	_hold_system = hold_sys
	#手持层做电线拖拽时要预判「这一格有没有东西」，建筑表只在这里暴露一个只读入口
	hold_sys.set_cell_probe(Callable(self, "get_build_at"))

#tag 取某格上的建筑物（不做任何修改，供拖拽预览判占用）
func get_build_at(grid_pos:Vector2i) -> SWBuildItemDefine:
	return build_manager.getBuild(grid_pos)
	
#tag 清除地图上所有元件
func clear_all_builds() -> void:
	#任务必须一并作废：它们引用的建筑马上就要离开地图，继续跑只会写坏电路
	_job_epoch += 1
	_place_jobs.clear()
	_place_total = 0
	_place_created = 0
	_place_evaluated = 0
	_place_running = false
	_clipboard_busy = false
	_remove_busy = false
	_job_hide()
	_pendingRemovedBuilds.clear()
	_pendingPlacedBuilds.clear()
	_pendingReplacedBuilds.clear()
	_selected_builds.clear()
	_clip_states.clear()
	clockBuildArr.clear()
	io_input_arr.clear()
	io_output_arr.clear()
	#上一份世界的电路/编译产物/求值引擎必须跟着一起释放：它们反引用着旧建筑，
	#只清建筑表的话，换几次存档就残留几份完整世界（这是内存冲上 2GB 的主因）
	if circuit_control:
		circuit_control.clearAllCircuits()
	build_manager.clearAllBuilds()
	# netId 全局计数整体作废：全量清除后从 0 重新分配，防旧会话 id 与新 net 冲突；
	# 帧槽（LED/寄存器/非门/按钮亮灭的 shader 帧选择）同步重置
	if circuit_control:
		circuit_control.resetNetIdCounter()
	var tex := SWSignalTexture.instance
	if tex != null:
		tex.resetFrameSlots()
	# LED 颜色槽与帧槽同步整体作废（旧组件靠 slot_gen 失配重分配）
	if SWLedColorTexture.instance != null:
		SWLedColorTexture.instance.reset_slots()
	var v := _get_view()
	if v != null:
		# 区块上的建筑引用与 CPU 缓冲也属于旧世界，先彻底清掉再标记全量重建
		v.sw_draw_manager.clearChunkCaches()
		v.sw_draw_manager.updataAllChunks()

#加载存档数据（同步版本；GUT/无 UI 场景用）
func load_save_data(data: Dictionary) -> void:
	clear_all_builds()
	var builds_arr = data.get("builds", [])
	if not builds_arr is Array:
		return
	#所有隧道：加载期 addBuild 的 on_idled 按数组顺序试探过配对，统一交给几何重配按位置确定性重建
	var unpaired_tunnels:Array[SWBuildWireTunnel] = []
	for b in builds_arr:
		_add_build_from_save(b, unpaired_tunnels)
	_repair_tunnel_pairs(unpaired_tunnels)
	circuit_control.updateBuildCircuit(build_manager.getAllBuilds())
	#时钟不依赖放置操作注册：加载后统一扫描，保证存档里的计数器自动运行
	_rebuild_clock_registry()
	_refresh_after_load()

#读档分帧版本：建建筑按 LOAD_BUILD_STEP 一批、电路重建按 STAGED_STEP 一批，
#两批之间让出主线程刷进度条。阶段顺序与 load_save_data 完全一致
#（重建结果对建筑遍历顺序敏感，不能跳步也不能重排）。
#on_progress.call(percent:float, text:String)
const LOAD_BUILD_STEP:int = 512
const LOAD_BUILD_BUDGET_USEC:int = 50000
const LOAD_STAGE_TEXT:Array[String] = ["连接电路", "清空旧电路", "重建端口", "建立网络", "整理网络", "绑定电路", "构建表达式", "划分电路", "求解电路"]
func load_save_data_async(data: Dictionary, on_progress:Callable = Callable()) -> void:
	var v := _get_view()
	var tree:SceneTree = v.get_tree() if v != null else null
	if tree == null:
		load_save_data(data)
		return
	_report_progress(on_progress, 0.0, "清空地图")
	clear_all_builds()
	if MEM_AUDIT_ON_LOAD:
		print_memory_audit("清空后")
	var builds_arr = data.get("builds", [])
	if not builds_arr is Array:
		return
	var total:int = builds_arr.size()
	var unpaired_tunnels:Array[SWBuildWireTunnel] = []
	var i:int = 0
	while i < total:
		var t0:int = Time.get_ticks_usec()
		while i < total:
			var next:int = mini(i + LOAD_BUILD_STEP, total)
			for k in range(i, next):
				_add_build_from_save(builds_arr[k], unpaired_tunnels)
			i = next
			if Time.get_ticks_usec() - t0 >= LOAD_BUILD_BUDGET_USEC:
				break
		_report_progress(on_progress, 0.02 + 0.48 * float(i) / float(total), "创建建筑 %d/%d" % [i, total])
		if i < total:
			await tree.process_frame
	_repair_tunnel_pairs(unpaired_tunnels)
	if MEM_AUDIT_ON_LOAD:
		print_memory_audit("建筑建完")
	_report_progress(on_progress, 0.50, "连接电路")
	await tree.process_frame
	var allBuilds:Array[SWBuildItemDefine] = build_manager.getAllBuilds()
	await circuit_control.updateBuildCircuitStaged(allBuilds, tree, func(stage:int, p:float) -> void:
		_report_progress(on_progress, 0.50 + 0.45 * (float(stage) + p) / 9.0, LOAD_STAGE_TEXT[stage]))
	if MEM_AUDIT_ON_LOAD:
		print_memory_audit("电路建完")
		# 单独看程序侧规模：这两张缓存每项都是「电路 → 整份 gate 表」，是除建筑外最大的候选
		print("[MEM]prog compiled: gates=%d slots=%d | simplified: gates=%d slots=%d" % [
				_sum_prog_field(circuit_control._compiled_progs, "gate_count"),
				_sum_prog_field(circuit_control._compiled_progs, "slot_count"),
				_sum_prog_field(circuit_control._simplified_progs, "gate_count"),
				_sum_prog_field(circuit_control._simplified_progs, "slot_count")])
	_report_progress(on_progress, 0.98, "刷新画面")
	await tree.process_frame
	#时钟注册放在最后一次让帧之后：注册即开始走拍，提前注册会多跑一拍计数器
	_rebuild_clock_registry()
	_refresh_after_load()
	_report_progress(on_progress, 1.0, "完成")

func _report_progress(on_progress:Callable, pct:float, text:String) -> void:
	if on_progress.is_valid():
		on_progress.call(clampf(pct, 0.0, 1.0), text)

func _refresh_after_load() -> void:
	#首轮求值只把新电平写进 net.curSignal 与脏集，纹理要等下一次 tick 才刷；
	#读档后先消费一次脏集，电线颜色才能和贴图一起立刻正确
	#再按 curSignal 全量对齐一次：不进编译 prog 的 net（纯连线岛/旧组件链求值）
	#首轮回填不标脏，脏集消费不到它们，HIGH 会被显示成 LOW 直到第一次翻转
	circuit_control.syncAllSignalLevels()
	var changed:Array[SWBuildItemDefine] = []
	refresh_signal_chunks(changed)
	var v := _get_view()
	if v != null:
		v.sw_draw_manager.updataAllChunks()
		v.sw_draw_manager.on_view_rect_changed()
	if MEM_AUDIT_ON_LOAD:
		print_memory_audit("读档后")

# 读档各阶段打一行 [MEM] 汇总（内存诊断开关，排查完可置 false）
const MEM_AUDIT_ON_LOAD: bool = true
# ========== 内存诊断 ==========
# 读档结束后打一行汇总：静态内存总量 + 各主要容器的条目数。
# 比对着看就能判断「内存是不是随读档次数上涨」（上涨 = 旧世界还被人引用着），
# 也能看出大头在建筑侧、电路程序侧还是区块缓冲侧。不需要时把开关置 false。
func print_memory_audit(tag: String = "") -> void:
	if build_manager == null:
		return
	var builds:int = build_manager.getBuildCount()
	var circuits:int = 0
	var progs:String = "0/0/0/0"
	var nets:int = 0
	var neighbors:int = 0
	if circuit_control != null:
		circuits = circuit_control.circuits.size()
		progs = "%d/%d/%d/%d" % [circuit_control._compiled_progs.size(),
				circuit_control._simplified_progs.size(),
				circuit_control._cpu_backends.size(),
				circuit_control._gpu_backends.size()]
		nets = circuit_control._netById.size()
		neighbors = circuit_control._neighborsCache.size()
	var chunks:int = 0
	var idle_cache:int = 0
	var chunk_buf_bytes:int = 0
	var v := _get_view()
	if v != null and v.sw_draw_manager != null:
		var dm = v.sw_draw_manager
		chunks = dm._chunkInstance.size()
		idle_cache = dm._idleChunkCache.size()
		for chunkIns:SWDefine.SWDrawChunkData in dm._chunkInstance.values():
			if chunkIns.mesh_instance != null:
				chunk_buf_bytes += chunkIns.mesh_instance._cpuBuffer.size() * 4
	print("[MEM]%s static=%.1fMB obj=%d orphan=%d builds=%d circuits=%d prog(c/s/cpu/gpu)=%s nets=%d neighbors=%d chunks=%d idleCache=%d chunkBuf=%.1fKB" % [
		tag,
		float(OS.get_static_memory_usage()) / (1024.0 * 1024.0),
		int(Performance.get_monitor(Performance.OBJECT_COUNT)),
		int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT)),
		builds, circuits, progs, nets, neighbors, chunks, idle_cache,
		float(chunk_buf_bytes) / 1024.0])

# 汇总一张「电路 → SWGateProgram」缓存里某个字段的总和（内存诊断用，读档后跑一次）
func _sum_prog_field(progs:Dictionary, field:String) -> int:
	var total:int = 0
	for prog in progs.values():
		if prog != null:
			total += int(prog.get(field))
	return total

#存档里的旧定义名 -> 现定义名（合并过的元件：旧存档不能因此读不回来）
const DEF_NAME_ALIAS:Dictionary = {
	"输出接口move":"输出接口",
	"输出接口rotation":"输出接口",
}

#存档的一条建筑记录 -> 建筑对象并加入地图；失败返回 null
func _add_build_from_save(b:Dictionary, unpaired_tunnels:Array[SWBuildWireTunnel]) -> SWBuildItemDefine:
	var pos_dict = b.get("pos", {})
	var def_name = b.get("def", "")
	var rot = b.get("rot", 0)
	var comp_type = b.get("comp_type", 0)
	var circuit_on = b.get("circuit_on", false)
	var signal_state = b.get("signal_state", 0)
	var in_loop = b.get("in_loop", false)
	var pos = Vector2i(pos_dict.get("x", 0), pos_dict.get("y", 0))
	#定义资源已被合并：先按名字直取，取不到再走别名表（旧存档里的 move/rotation 两个定义）。
	#必须先 ResourceLoader.exists：旧定义名对应的 .tres 已删，直接 load 会往控制台喷一条错误
	var def_path = "res://res/" + str(def_name) + ".tres"
	if not ResourceLoader.exists(def_path) and DEF_NAME_ALIAS.has(def_name):
		def_path = "res://res/" + str(DEF_NAME_ALIAS[def_name]) + ".tres"
	var build_def = load(def_path) as SWBuildDefine if ResourceLoader.exists(def_path) else null
	if not build_def:
		return null
	var build = SWDefine.SWBuildCreator(pos, build_def, rot)
	build.circuit_on = circuit_on
	build.signal_state = signal_state
	build.in_loop = in_loop
	#存档里的 tunnel_pair_id 是上一次会话的 build id，加载时 id 重新分配，直接采信会指向
	#不相干的建筑甚至空引用（connectWireGroup 会拿到 Nil）。一律不恢复，交给几何重配统一重建。
	if build is SWBuildWireTunnel:
		unpaired_tunnels.append(build)
	#元件内部状态（开关按下、时钟电平、寄存器锁存）在重建电路前恢复
	build.load_state(b.get("state", {}))
	build_manager.addBuild(build)
	return build
#endregion

#region buildLayer事件(剪切、复制、删除选中、建筑物点击)
#tag buildLayer剪切
func _do_cut() -> void:
	if not can_edit_clipboard():
		return
	if _selected_builds.size() == 0 or not _hold_system:
		return
	var builds:Array[SWBuildItemDefine] = _selected_builds.keys()
	var center := _getSelectedBuildCenter()
	#剪切同样写系统剪贴板：必须在删除前序列化（源对象虽由 builds 持引用，先取最稳妥）
	SWCircuitClipboard.write_clipboard(SWCircuitClipboard.encode(builds, center))
	_selected_builds.clear()
	var notifyChunkPosArr = getNotifyChunkPosArr(builds)
	# 电路必须重建：不重建的话时钟注册表还留着被删的时钟，
	# 每帧继续 tick → 已经删掉的电路还在跑（用户反馈的「删除后电路依旧在跑」）。
	# 剪切还要接着做分帧克隆：两个异步任务会抢进度条，所以排到重建完之后再开工；
	# 克隆只依赖定义/坐标/朝向/元件状态（源对象由 builds 持有，删表不影响）
	_start_remove_and_followup(builds, notifyChunkPosArr,
		func() -> void: _start_clipboard_job(builds, center))

#tag buildLayer手持为空时按 Q：把鼠标所在格的元件复制一份到手持（原元件不删）
func _on_pick_key() -> bool:
	var v := _get_view()
	if v == null:
		return false
	var viewport := v.get_viewport()
	if viewport == null:
		return false
	var world_pos = SWCommon.GetGlobalPosByViewPos(viewport.get_mouse_position(), viewport)
	var grid_pos:Vector2i = SWCommon.GetGridPos(Vector2i(world_pos))
	return pick_build_at(grid_pos)

#tag 拾取指定格子的元件进手持。只在空手时生效；空格/背景返回 false。
#只复制不删除：原元件留在原地，手上拿到一份克隆，换格点一下就完成一次快速复制。
func pick_build_at(grid_pos:Vector2i) -> bool:
	if not can_edit_clipboard() or _hold_system == null:
		return false
	#手持物品为空才拾取：手上已有工具/剪贴板内容时不抢 Q
	if not _hold_system.is_hold_empty():
		return false
	var build:SWBuildItemDefine = build_manager.getBuild(grid_pos)
	if build == null or build.buildDefine == null or build.bIsToBeRemoved():
		return false
	var builds:Array[SWBuildItemDefine] = [build]
	var center:Vector2i = build.buildAxisPos
	#与复制同口径：写系统剪贴板，Ctrl+V 也能再粘一份
	SWCircuitClipboard.write_clipboard(SWCircuitClipboard.encode(builds, center))
	_start_clipboard_job(builds, center)
	return true

#tag buildLayer粘贴（Ctrl+V：从系统剪贴板读结构化字符串，恢复到手持层）
func _do_paste() -> void:
	if not can_edit_clipboard() or not _hold_system:
		return
	var text := SWCircuitClipboard.read_clipboard()
	if text.is_empty():
		return
	paste_blueprint_text(text)


# 蓝图文件 / 外部字符串走与 Ctrl+V 完全相同的解码和手持预览链路。
# 返回 false 表示当前不能粘贴或字符串不是有效电路剪贴板数据。
func paste_blueprint_text(text: String) -> bool:
	if not can_edit_clipboard() or _hold_system == null:
		return false
	var records := SWCircuitClipboard.decode(text)
	if records.is_empty():
		return false
	var builds := SWCircuitClipboard.records_to_builds(records, DEF_NAME_ALIAS)
	if builds.is_empty():
		return false
	#粘贴会覆盖当前手持：若有旧选中先恢复底色再清掉（与复制同口径，避免选中圈残留）
	if _selected_builds.size() > 0:
		var old:Array[SWBuildItemDefine] = _selected_builds.keys()
		var notify = getChunkPosArrOf(old)
		for b in old:
			build_manager.setBuildState(b, SWDefine.BuildState.IDLE)
		_selected_builds.clear()
		var v := _get_view()
		if v != null:
			v.sw_draw_manager.updataChunks(notify, old, {}, 250000, true)
	#pos 已是相对选中中心的偏移：以原点为中心重建，放置手感与复制一致
	_start_clipboard_job(builds, Vector2i.ZERO)
	return true


# 可保存为蓝图的元件数量（HUD 用来启用/禁用“保存为蓝图”）：
# 优先算框选中的元件；复制/剪切后选择被清空、内容进到手持层，
# 这时也允许把手持内容存成蓝图，否则按钮会一直是灰的
func get_selected_build_count() -> int:
	if _selected_builds.size() > 0:
		return _selected_builds.size()
	if _hold_system != null:
		return _hold_system.get_hold_build_count()
	return 0


# 把当前选中元件编码成与复制相同的结构化字符串；没有选中时改编码手持内容。
# 不清除选择、不启动手持预览。
func encode_selected_blueprint() -> String:
	if _selected_builds.size() > 0:
		var builds:Array[SWBuildItemDefine] = _selected_builds.keys()
		var center := _getSelectedBuildCenter()
		return SWCircuitClipboard.encode(builds, center)
	if _hold_system == null:
		return ""
	#手持克隆的坐标已是相对手持中心的偏移，中心取原点；
	#克隆不建电路组件，元件状态（接口名/开关/寄存器）要从 _clip_states 取回
	return SWCircuitClipboard.encode(_hold_system.get_hold_builds(), Vector2i.ZERO, _clip_states)

#tag buildLayer删除选中
func _do_delete_selected() -> void:
	if _selected_builds.size() == 0:
		return
	var builds:Array[SWBuildItemDefine] = []
	for build in _selected_builds:
		builds.append(build)
	var notifyChunkPosArr = getNotifyChunkPosArr(builds)
	_selected_builds.clear()
	# 标记与真正离表都交给善后任务：一次删 7w 时同步删要占住一帧 400+ms
	_start_remove_and_followup(builds, notifyChunkPosArr)

# 删除建筑后统一善后（同步版）：重建电路 + 从时钟注册表移除被删的时钟。
# 把「重建电路」和「清时钟」绑在一起，避免任何删除路径漏掉其中一步
# （历史上 _do_cut / _do_delete_selected 就漏了整段，导致删掉的时钟仍在驱动电路求值）。
# removed 会被就地追加「受影响的建筑」，供调用方一起刷新区块。
# 一次删上万个元件请走 _start_remove_followup（它会转成分帧版）。
func _notify_circuit_after_removed(removed:Array[SWBuildItemDefine],
		notifyChunkPosArr:Array) -> void:
	# 1) 重建电路：只重建还活着的建筑，把受影响的区块并进通知集
	if circuit_control != null:
		var seeds:Array[SWBuildItemDefine] = circuit_control.collectRemoveSeeds(removed)
		var affected:Array[SWBuildItemDefine] = circuit_control.updateBuildCircuit(seeds)
		# 被删建筑独占的旧电路不会有活成员去 reset，必须在这里摘掉，
		# 否则 circuits / 编译产物 / 求值后端 / 信号纹理槽位会一路泄漏
		circuit_control.dropCircuits(circuit_control.detachRemoved(removed))
		_append_affected_chunks(affected, notifyChunkPosArr)
	# 2) 清时钟注册
	_cleanup_clocks_after_removed(removed)
	# 3) 结构改过了
	_mark_circuit_edited()

# 把受影响的建筑并进通知区块集（去重用字典：affected 可能上万，在数组上 has() 是平方级）
func _append_affected_chunks(affected:Array[SWBuildItemDefine], notifyChunkPosArr:Array) -> void:
	var seen:Dictionary[Vector2i,bool] = {}
	for cp:Vector2i in notifyChunkPosArr:
		seen[cp] = true
	for b:SWBuildItemDefine in affected:
		if b == null:
			continue
		var cp:Vector2i = SWCommon.GetChunkPos(b.buildAxisPos)
		if seen.has(cp):
			continue
		seen[cp] = true
		notifyChunkPosArr.append(cp)

# 从时钟注册表移除（含「被删的建筑本身是时钟」的情况）
func _cleanup_clocks_after_removed(removed:Array[SWBuildItemDefine]) -> void:
	for build in removed:
		if build is SWBuildClockSiggen:
			delClockBuild(build)
		else:
			io_input_arr.erase(build)
			io_output_arr.erase(build)
	# 兜底：注册表里凡是已经不在建筑表内的时钟一律清掉。
	# 只遍历注册表（通常只有几个时钟），代价可忽略；
	# 这样可以覆盖「时钟被间接删除」等没走到上面分支的情况。
	if not clockBuildArr.is_empty():
		var stale:Array[SWBuildItemDefine] = []
		for build in clockBuildArr.keys():
			if build == null or build.bIsToBeRemoved() or build_manager.getBuild(build.buildAxisPos) != build:
				stale.append(build)
		for build in stale:
			delClockBuild(build)
	# 接口元件同样兜底清一遍：删掉的输入/输出口留着会让每拍白跑一次 writeInstances
	var stale_ports:Array = []
	for build in io_input_arr.keys():
		if build == null or build.bIsToBeRemoved() or build_manager.getBuild(build.buildAxisPos) != build:
			stale_ports.append(build)
	for build in io_output_arr.keys():
		if build == null or build.bIsToBeRemoved() or build_manager.getBuild(build.buildAxisPos) != build:
			stale_ports.append(build)
	for build in stale_ports:
		io_input_arr.erase(build)
		io_output_arr.erase(build)
	#删掉中间某个接口后，同方向剩下的要往前补号（不留 output_south_0/_2 这种断号）
	_reassign_port_names()

# 删除善后入口（建筑已经离表，比如右键擦除）：小批量同步跑完，大批量转分帧。
# 需要「先标 TO_BE_REMOVED、再分帧真正离表」的路径（Delete / 剪切）请走 _start_remove_and_followup。
# on_done 在善后全部做完后调：剪切的克隆任务靠它跟重建任务串行，不去抢进度条。
func _start_remove_followup(removed:Array[SWBuildItemDefine], notifyChunkPosArr:Array,
		on_done:Callable = Callable()) -> void:
	_start_remove_common(removed, notifyChunkPosArr, on_done, false)

# 删除入口（Delete / 剪切）：一次删 7w 时光 delBuilds 那一帧就要 400+ms。
# 先把整批标成 TO_BE_REMOVED（纯状态赋值，电路当场就视作断开），
# 再分帧离表 + 分帧善后，全程只吃 JOB_SLICE_USEC 量级的单帧时间。
func _start_remove_and_followup(removed:Array[SWBuildItemDefine], notifyChunkPosArr:Array,
		on_done:Callable = Callable()) -> void:
	_start_remove_common(removed, notifyChunkPosArr, on_done, true)

func _start_remove_common(removed:Array[SWBuildItemDefine], notifyChunkPosArr:Array,
		on_done:Callable, do_delete:bool) -> void:
	var v := _get_view()
	var tree:SceneTree = v.get_tree() if v != null else null
	# 四个入口都被闸门挡着，所以「善后进行中又被调」理论上走不到；
	# 真走到也只跑同步版——删除已经在选择集里定下了，善后绝不能漏。
	if removed.size() < BULK_REMOVE_THRESHOLD or tree == null \
			or _remove_busy or _place_running or _clipboard_busy:
		if do_delete:
			build_manager.setBuildsState(removed, SWDefine.BuildState.TO_BE_REMOVED)
			build_manager.delBuilds(removed)
		_notify_circuit_after_removed(removed, notifyChunkPosArr)
		if v != null:
			v.sw_draw_manager.updataChunks(notifyChunkPosArr)
		if on_done.is_valid():
			on_done.call()
		return
	# 不 await：标记 → 分帧离表 → 分帧善后都在后面的帧里跑，当前帧立即交还给输入/绘制
	_run_remove_job(removed, notifyChunkPosArr, tree, on_done, do_delete)

# 分帧删除 + 善后：整批标 TO_BE_REMOVED → 分帧离表 → 抹画面 → 按预算取种子
# → 9 阶段重建 → 摘旧电路 → 清时钟 → 补刷受影响区块。
# epoch 变了（清空世界 / 读档）就自行退出，别把旧建筑写回电路。
func _run_remove_job(removed:Array[SWBuildItemDefine], notifyChunkPosArr:Array,
		tree:SceneTree, on_done:Callable, do_delete:bool = false) -> void:
	_remove_busy = true
	_job_start_msec = Time.get_ticks_msec()
	var epoch:int = _job_epoch
	var total:int = removed.size()
	# 1) 整批标记待删除：一趟纯状态赋值，但意义是「电路当场视作断开」，
	#    取种子与重建都靠它把这些建筑挡在重建集外
	if do_delete:
		build_manager.setBuildsState(removed, SWDefine.BuildState.TO_BE_REMOVED)
	# 让当前帧的输入/绘制收尾，再开始吃预算
	await tree.process_frame
	if epoch != _job_epoch:
		_remove_busy = false
		return
	var v := _get_view()
	if do_delete:
		# 2) 分帧离表：一次删 7w 时这里原本要占住一帧 400+ms
		var j:int = 0
		while j < total:
			var t_del:int = Time.get_ticks_usec()
			while j < total:
				var next:int = mini(j + JOB_REMOVE_DEL_STEP, total)
				var part:Array[SWBuildItemDefine] = []
				part.assign(removed.slice(j, next))
				build_manager.delBuilds(part)
				j = next
				if Time.get_ticks_usec() - t_del >= JOB_SLICE_USEC:
					break
			_job_report("删除元件 %d/%d" % [j, total], 0.02 + 0.23 * float(j) / float(total))
			if j < total:
				await tree.process_frame
				if epoch != _job_epoch:
					_remove_busy = false
					return
	# 3) 抹掉画面：重建还要跑好几帧，不能让删掉的元件一直留在屏幕上
	if v != null:
		v.sw_draw_manager.updataChunks(notifyChunkPosArr)
	var affected:Array[SWBuildItemDefine] = []
	if circuit_control != null:
		# 4) 取重建种子：整片删除时种子只有周长量级
		var state:Dictionary = circuit_control.beginRemoveSeeds()
		var i:int = 0
		while i < total:
			var t_seed:int = Time.get_ticks_usec()
			while i < total:
				var next:int = mini(i + JOB_REMOVE_STEP, total)
				circuit_control.collectRemoveSeedsStep(state, removed, i, next)
				i = next
				if Time.get_ticks_usec() - t_seed >= JOB_SLICE_USEC:
					break
			_job_report("整理删除 %d/%d" % [i, total], 0.25 + 0.1 * float(i) / float(total))
			if i < total:
				await tree.process_frame
				if epoch != _job_epoch:
					_remove_busy = false
					return
		var seeds:Array[SWBuildItemDefine] = circuit_control.endRemoveSeeds(state)
		# 5) 9 阶段重建：活着的建筑每帧吃 JOB_CIRCUIT_BUDGET_USEC
		affected = await circuit_control.updateBuildCircuitStaged(seeds, tree,
			func(stage:int, p:float) -> void:
				_job_report(LOAD_STAGE_TEXT[stage],
					0.35 + 0.65 * (float(stage) + clampf(p, 0.0, 1.0)) / 9.0),
			JOB_CIRCUIT_BUDGET_USEC, JOB_CIRCUIT_STEP)
		if epoch != _job_epoch:
			_remove_busy = false
			return
		# 6) 被删建筑独占的旧电路在这里摘掉（没人会替它们 reset）
		circuit_control.dropCircuits(circuit_control.detachRemoved(removed))
	# 7) 清时钟注册 + 补刷受影响区块
	_cleanup_clocks_after_removed(removed)
	_mark_circuit_edited()
	_append_affected_chunks(affected, notifyChunkPosArr)
	if v != null:
		v.sw_draw_manager.updataChunks(notifyChunkPosArr)
	_remove_busy = false
	_job_hide()
	if on_done.is_valid():
		on_done.call()

#tag buildLayer复制
func _do_copy() -> void:
	if not can_edit_clipboard():
		return
	if _selected_builds.size() == 0 or not _hold_system:
		return
	var builds:Array[SWBuildItemDefine] = _selected_builds.keys()
	var center := _getSelectedBuildCenter()
	#结构化字符串写进系统剪贴板（Ctrl+V 可跨会话/外部粘贴恢复）；手持预览照旧立即建
	SWCircuitClipboard.write_clipboard(SWCircuitClipboard.encode(builds, center))
	var notifyChunkPosArr = getChunkPosArrOf(builds)
	for build in builds:
		build_manager.setBuildState(build,SWDefine.BuildState.IDLE)
	_selected_builds.clear()
	var v := _get_view()
	if v != null:
		#复制后选中圈只是恢复原底色：同样走增量颜色补丁（LOD 下也要恢复）
		v.sw_draw_manager.updataChunks(notifyChunkPosArr, builds, {}, 250000, true)
	_start_clipboard_job(builds, center)

#tag buildLayer删除选中、剪切、复制
func _on_event_key(event: InputEventKey) -> bool:
	if event.is_pressed():
		#后台任务期间的增删会打乱分阶段重建的中间态，也违反「任务未完成禁用复制/剪切」
		if _clipboard_busy or _place_running or _remove_busy:
			return false
		if event.keycode == KEY_DELETE:
			_do_delete_selected()
			return true
		#Q：空手拾取鼠标所在格的元件（复制一份进手持，原元件保留）；手持非空时不响应
		if event.keycode == KEY_Q and not event.is_echo():
			return _on_pick_key()
		#粘贴不要求有选中：从系统剪贴板恢复（ Ctrl+V ）
		if event.ctrl_pressed and event.keycode == KEY_V:
			_do_paste()
			return true
		if event.ctrl_pressed and _selected_builds.size() > 0:
			if event.keycode == KEY_X:
				_do_cut()
				return true
			elif event.keycode == KEY_C:
				_do_copy()
				return true
	return false
	
#tag buildLayer左键按下	
func _on_left_pressed(v:SWBuildLayer) -> bool:
	var viewport := v.get_viewport()
	var mouse_pos := viewport.get_mouse_position()
	var world_pos = SWCommon.GetGlobalPosByViewPos(mouse_pos, viewport)
	var grid_pos:Vector2i = SWCommon.GetGridPos(Vector2i(world_pos))
	return click_build_at(grid_pos)

#tag 点击某格上的元件（鼠标位置换算成格子后进这里；测试走同一入口，
#不依赖真实鼠标位置——headless 下 viewport.get_mouse_position 拿不到坐标）
func click_build_at(grid_pos:Vector2i) -> bool:
	#任务期间点按钮会在半重建的电路上做增量求值，直接忽略这次点击
	if _clipboard_busy or _place_running:
		return false
	var v := _get_view()
	if v == null:
		return false
	var build = build_manager.getBuild(grid_pos)
	#print("[Build] grid=", grid_pos, " build=", build, " total=", build_manager.getAllBuilds().size())
	if build and (build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.BUTTON or build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.SWITCH):
		if build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.BUTTON:
			#tag 地图上的元件被点击
			build.onPressed(true)
		elif build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.SWITCH:
			build.onPressed(!build.pressed)
		var newBuilds = circuit_control.buildSignalChanged(build)
		newBuilds.append(build)
		refresh_signal_chunks(newBuilds)
		#拨开关/按按钮只是源电平变了：分屏壳要知道（导出时要带上），但不停拍
		source_state_changed.emit()
		if build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.BUTTON:
			_pressed_button_pos = grid_pos
		v.get_viewport().set_input_as_handled()
		return true
	if build and (build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.EXTERNAL_INPUT \
			or build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.EXTERNAL_OUTPUT):
		#tag 地图上的接口元件被点击：交给 HUD 改名，电路层本身没有行为
		edit_build_requested.emit(build)
		v.get_viewport().set_input_as_handled()
		return true
	return false
	
#tag buildLayer左键释放
func _on_left_released(v:SWBuildLayer) -> bool:
	if _clipboard_busy or _place_running:
		return false
	if _pressed_button_pos != Vector2i(-9999, -9999):
		var grid_pos:Vector2i = SWCommon.GetGridPos(Vector2i(_pressed_button_pos))
		var build = build_manager.getBuild(grid_pos)
		if build and (build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.BUTTON or build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.SWITCH):
			if build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.BUTTON:
				#tag 地图上的元件被点击释放
				build.onPressed(false)
			elif build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.SWITCH:
				pass
			var newBuilds = circuit_control.buildSignalChanged(build)
			newBuilds.append(build)
			refresh_signal_chunks(newBuilds)
			source_state_changed.emit()
		_pressed_button_pos = Vector2i(-9999, -9999)
		return true
	return false
	
#tag buildLayer鼠标事件
func _on_event_mouse_button(event: InputEventMouseButton) -> bool:
	var v := _get_view()
	if v == null:
		return false
	if event.is_pressed():
		if event.button_index == MOUSE_BUTTON_LEFT:
			_on_left_pressed(v)
	elif event.is_released():
		if event.button_index == MOUSE_BUTTON_LEFT:
			_on_left_released(v)
	return false
	
#tag buildLayer事件
func handle_input(event: InputEvent) -> bool:
	if _get_view() == null:
		return false
	if event is InputEventKey:
		return _on_event_key(event as InputEventKey)
	elif event is InputEventMouseButton:
		return _on_event_mouse_button(event as InputEventMouseButton)
	return false
	
#endregion

#region 建筑物时钟每帧更新
#tag 建筑物时钟每帧更新
var clockBuildArr:Dictionary[SWBuildItemDefine,bool] = {}
# ===== 时钟分派口径（CLOCK_DISPATCH_HZ 重建，契约见 test/circuit/test_clock_hz.gd）=====
# 按挂钟时间判定，不用物理 delta：慢帧时物理会补跑多个子步，照 delta 累加会让同一帧叠出好几拍。
#   ≤30Hz：按相位推进。一周期两相位，推进间隔 = 1/(2·hz) 秒，一次只跑一拍。
#   >30Hz：固定每秒 30 次推进，一次批量跑 hz/30 拍（用户口径：3000Hz → 每次 100 拍，走 run_ticks）。
#          闸门取 31250µs（≈32Hz）而不是 30Hz 的 33333µs：60fps 下 2 帧=33.34ms 刚好踩在
#          33333µs 边缘，轻微抖动就掉到 3 帧一次（实测只跑到 2400 拍/秒），密一点抵掉帧量化。
#   上限 100MHz（面板滑动条拉到顶）。非整除频率（如 45Hz=1.5 拍/次）用 _take_cycles 摊平零头，
#   不能永远少算：90 次推进总拍数 ≈ 135。
const CLOCK_DISPATCH_HZ:float = 30.0       # 相位推进 / 批量推进的分界
const CLOCK_BATCH_GAP_USEC:int = 31250     # 高频档固定闸门（≈32Hz，比 30 密一点抵帧量化）
const CLOCK_MAX_HZ:float = 100000000.0     # 上限 100MHz（面板滑动条拉到顶）
var clk_gap_usec:int = 16667               # 当前推进间隔（µs），由 set_clock_hz 计算（默认 30Hz）
var _clock_hz:float = 30.0                 # 当前时钟频率
var _cycles_per_step_f:float = 1.0         # 每次推进拍数（浮点，含零头）
var _cycle_acc:float = 0.0                 # 零头累加器（_take_cycles 摊平非整除频率）

func set_clock_hz(hz:float) -> void:
	#分屏调试：右屏的 clk 就是调试刷新率（子线程节拍），别拿它去改 _clock_hz ——
	#_clock_hz 只在整屏电路界面（tick 自走）里有意义，改了会污染退出分屏后的节奏
	if live_debug_mode:
		set_live_debug_hz(hz)
		return
	_clock_hz = clampf(hz, 1.0, CLOCK_MAX_HZ)
	_cycle_acc = 0.0
	if _clock_hz <= CLOCK_DISPATCH_HZ:
		# 按相位：一周期两相位，间隔 1/(2·hz)
		clk_gap_usec = int(round(1000000.0 / (2.0 * _clock_hz)))
		_cycles_per_step_f = 1.0
	else:
		# 高频档：固定闸门，一次 hz/30 拍批量推进
		clk_gap_usec = CLOCK_BATCH_GAP_USEC
		_cycles_per_step_f = _clock_hz / 30.0
	# 子线程运行器自己按设定值算 chunk/gap，切档后立刻同步（不用等下一拍）
	if circuit_control != null:
		circuit_control.set_jit_rate(_clock_hz)

func get_clock_hz() -> float:
	return _clock_hz


# ===== 分屏调试：调试刷新率（性能面板 clk 滑条接这个） =====
func set_live_debug_hz(hz:float) -> void:
	#1Hz..1kHz：调试界面不需要更高；子线程 gap 最小 1ms，再高也没意义
	live_debug_hz = clampf(hz, 1.0, 1000.0)
	if circuit_control != null:
		circuit_control.set_jit_rate(live_debug_hz)


func get_live_debug_hz() -> float:
	return live_debug_hz

# 每次推进的整拍数（向下取整，零头由 _take_cycles 摊平）。≤30Hz 恒为 1。
func get_cycles_per_step() -> int:
	return maxi(1, int(_cycles_per_step_f))

# 取本次推进应跑的拍数：把浮点拍数累加进零头器，取整数部分，余数留到下次。
# 45Hz（1.5 拍/次）→ 1,2,1,2… 交替，90 次合计 135，不永远少算。
func _take_cycles() -> int:
	_cycle_acc += _cycles_per_step_f
	var c:int = int(_cycle_acc)
	_cycle_acc -= float(c)
	return maxi(1, c)

# ===== 单帧预算与实测刷新率 =====
# 为什么需要预算：高频档一次要跑 hz/30 拍，100MHz 就是 333 万拍；run_ticks 内部是逐拍循环
# （没有稳态折叠），一次推进能把一整帧甚至几秒吃完 —— 设定值再高也用不上。
# 这里按实测单拍成本把本次拍数压进预算，差额直接丢掉（不攒着补）；
# 实际跑掉多少由「实际刷新率」读数如实显示。
const CLOCK_FRAME_BUDGET_USEC:int = 8000   # 单次推进的求值预算（µs，约半个 60fps 帧）
const CLOCK_FIRST_CYCLES:int = 256         # 还没测过单拍成本时的硬上限（防切档/改电路尖峰；大电路 256 拍≈20ms）
const CLOCK_HZ_WINDOW_USEC:int = 500000    # 0.5s 结算一次实测刷新率，读数不抖
var _us_per_cycle:float = 0.0              # 单拍成本滑动平均（µs）
var _actual_hz:float = 0.0                 # 实测刷新率（完整 clk 周期/秒）
var _hz_ticks:int = 0                      # 窗口内真跑掉的相位次数（两相 = 一个周期）
var _hz_win_usec:int = 0                   # 窗口起点（墙钟 µs）
var _last_cycles:int = 0                   # 上一次推进实际跑的整拍数（预算钳制后）

# 实测刷新率（完整 clk 周期/秒）：性能面板「实际刷新率」行读它。
# 与设定值不同 —— 单帧预算限速时它会低于设定值，这正是要显示出来的东西。
func get_actual_hz() -> float:
	return _actual_hz

# 上一次推进实际跑的整拍数（≤ get_cycles_per_step()）：面板 tooltip 用来说明被钳掉多少。
func get_last_cycles() -> int:
	return _last_cycles

# 本次推进允许跑多少拍：按实测单拍成本把拍数压进单帧预算，差额丢弃不补。
func _clamp_cycles(want:int) -> int:
	if want <= 1:
		return want
	var allow:int = CLOCK_FIRST_CYCLES
	if _us_per_cycle > 0.0:
		allow = maxi(1, int(float(CLOCK_FRAME_BUDGET_USEC) / _us_per_cycle))
	return mini(want, allow)

# 用本批的实际耗时更新单拍成本（滑动平均：单次抖动太大）。
func _update_cycle_cost(dt_usec:int, cycles:int) -> void:
	if cycles <= 0 or dt_usec <= 0:
		return
	var per:float = float(dt_usec) / float(cycles)
	_us_per_cycle = per if _us_per_cycle <= 0.0 else _us_per_cycle * 0.7 + per * 0.3

# 实测刷新率结算：窗口到期才更新一次，滞后约 0.5s 换稳定。
# 必须每帧都调（含所有早退分支）：停拍/暂停后读数要能掉到 0，不能冻在停之前的旧值。
func _settle_actual_hz(now_usec:int) -> void:
	if _hz_win_usec == 0:
		_hz_win_usec = now_usec
		return
	var span:int = now_usec - _hz_win_usec
	if span < CLOCK_HZ_WINDOW_USEC:
		return
	_actual_hz = float(_hz_ticks) * 0.5 * 1000000.0 / float(span)
	_hz_ticks = 0
	_hz_win_usec = now_usec

#本帧是否已处理过电路拍：一帧最多一拍，切断「掉帧→传播次数翻倍→更卡」的正反馈
var _last_tick_frame:int = -1
var _last_clock_usec:int = 0
func addClockBuild(build:SWBuildItemDefine) -> void:
	clockBuildArr[build]=true
	_register_io_port(build)
func delClockBuild(build:SWBuildItemDefine) -> void:
	clockBuildArr.erase(build)
	io_input_arr.erase(build)
	io_output_arr.erase(build)

# ===== 接口调试（外部输入/输出接口在电路场景里持续输入输出） =====
# 电路场景没有机器人：没人给外部输入口喂电平、也没人读外部输出，
# 结果就是电路整片不动、接口元件永远是个死图标，玩家改完电路无从验证。
# 这里按与机器人节拍同口径的方波自己喂**clk**，并把输出口读到的电平写回元件自身。
#
# 只喂 clk：detect_res_0..7 是**机器人每拍写进来的真实检测码**（不是时钟），
# 给它们翻方波会让解码电路乱跑、8 个元件一起闪，看上去像电路在发疯（实际是假信号）。
# 没有机器人时这些数据位就该是静止的，玩家要验证解码逻辑得回机器人场景看时序图。
# 关掉（排查用）时整段空转，输入口电平停在最后一次的值。
const IO_HALF_USEC:int = 125000   # 默认半拍（4Hz）：仅 set_clock_hz 之前的兜底；实际间隔由 _io_half_usec() 按 _clock_hz 算
#只有叫这个名字的输入口才当钟。其余输入名（detect_res_*）是数据位，一律不碰
const IO_CLOCK_NAME:String = "clk"
var interface_debug_enabled:bool = true
#外部输入接口（喂方波）与外部输出接口（读电平点亮自己），注册时机与时钟一致
var io_input_arr:Dictionary = {}
var io_output_arr:Dictionary = {}
var _io_level:bool = false
var _io_last_usec:int = 0
#分屏调试：右侧时序整个交给机器人节拍（见 step_clock_phase）。
#开着时 tick 直接早退：既不自翻时钟元件，也不按挂钟扫方波
var external_clock:bool = false
#分屏调试模式：双屏下的右侧电路是**调试界面**（分屏壳装配时置 true）。
#推进交给它自己的执行链：有时钟源的电路由 JIT 子线程按 live_debug_hz 连续跑，
#无 JIT 的退化为「每帧一拍」；主线程每帧只做一次「提交输入→取快照→回填显示」。
#为什么不再逐相位推：左侧节拍高 clk 时每帧要做上千次求值+显示回填，界面根本跟不上，
#而且右屏的 JIT 子线程与左侧节拍本来就不同步（左快右慢 = 两边状态走岔）。
var live_debug_mode:bool = false
#调试刷新率（Hz）：分屏时性能面板的 clk 滑条读写这个值（与 _clock_hz 分开）。
#60Hz ≈ 一拍一帧：元件状态肉眼可读，帧刷新取到的就是最新状态。
var live_debug_hz:float = 60.0
#单步模式：分屏壳在左侧暂停后置 true —— 右屏不再自动推进
#（否则子线程会把手动步进推的那一拍马上顶掉），只由 debug_step_phase 按相位推
var live_debug_paused:bool = false:
	set(v):
		if live_debug_paused == v:
			return
		live_debug_paused = v
		#进单步：立刻停掉后台子线程 —— 内置时钟的运行器没人拦着会继续按
		#live_debug_hz 推电路，暂停下来看到的就不是「停住的那一拍」。
		#恢复自动推进后由 _live_frame_sync 的求值路径重新懒建
		if v and circuit_control != null:
			circuit_control.stop_jit_runners()
#调试帧同步的帧去重（同 _last_tick_frame，tick 可能被多处调用）
var _live_sync_frame:int = -1
#观测模式（双屏联调 / 时序图）：右屏不再走 JIT 子线程，改为确定性的逐相位求值。
#entity_phase_drive = 被接管的实体自己在每个相位推（tick_fast → 高/低各一次）；
#否则本系统按观测频率每帧自走一个完整周期（不依赖 JIT，必有真实 clk 沿）。
var observe_mode: bool = false
var entity_phase_drive: bool = false
#进入观测前的 JIT 开关：退出时原样恢复（正式编辑模式可能本来就关着 JIT）
var _observe_prev_jit: bool = false
#观测自走的节拍累计（微秒）：按 live_debug_hz 限速，而不是每帧硬跑
var _observe_last_usec: int = 0
#观测模式下一个节拍只走半个周期，这里是当前该走的相位（false=低，true=高）。
#交替的真正目的：两个相位不能在同一帧里算完，否则画面永远只剩最后那个低相位
var _observe_phase_high: bool = false
#刚被 apply_clock_level 写过电平的 clk 口：step_clock_phase 就地消费成求值种子
var _io_pending_seeds:Array[SWBuildItemDefine] = []
#上一段待求值种子里有没有「clk 输入口」：step_clock_phase 据此决定这一相位是否整拍批量推进
var _io_pending_flipped:bool = false
#本系统被机器人节拍推着算了多少个相位（排障 / 用例断言用）
var phase_steps_total:int = 0

#把建筑按「接口元件」登记进来；不是接口的直接忽略（放置路径每个元件都会过一遍，很便宜）。
#assign_order = 放置路径：第一次登记时把 id 记成编号次序键（同方向的口按谁先放排 0、1、2）。
#读档路径传 false：那时的 id 是按存档顺序新发的，拿它当次序键就把「保存前摆的顺序」丢了
func _register_io_port(build:SWBuildItemDefine, assign_order:bool = true) -> void:
	if build == null or build.buildDefine == null:
		return
	match build.buildDefine.circuit_component_type:
		SWDefine.CircuitComponentType.EXTERNAL_INPUT:
			io_input_arr[build] = true
		SWDefine.CircuitComponentType.EXTERNAL_OUTPUT:
			io_output_arr[build] = true
		_:
			return
	if assign_order and int(build.get("port_order")) < 0:
		build.set("port_order", build.id)

# ===== 接口「方向名」统一重排 =====
# 规则（唯一定义处见 circuit/sw_io_direction.gd 的注释）：
#   * 名字 = <output_|input_><north|east|south|west>_<序号>，方向取**朝向的对置方向**；
#   * 同类型（输入/输出） + 同方向 里，按放置顺序从 0 连续编号，不同方向各排各的；
#   * 删掉中间那个，后面的往前补，不留断号；旋转 → 换到新方向的组里重新编号；
#   * 系统保留名（clk / move / rotation / push / detect_* / led_* / data_out）不参与编号，
#     旋转也不改名 —— 玩家在下拉框里选的名字不能被重排覆盖掉。
# 放置完成、删除善后、旋转、手动改名之后都要跑一遍（组内按几何位置排序，见 _port_order_less）
func _reassign_port_names() -> void:
	# 抽出还活着的接口元件，按「是否输出 + 名字方向」分组
	var groups:Dictionary = {}
	for is_output in [true, false]:
		var arr:Dictionary = io_output_arr if is_output else io_input_arr
		for build in arr.keys():
			if build == null or build.bIsToBeRemoved():
				continue
			# 已经不在建筑表里的（间接删除）不参与：它马上要被清出注册表
			if build_manager.getBuild(build.buildAxisPos) != build:
				continue
			if SWIODirection.is_system_name(str(build.get("io_name"))):
				continue
			# 注册表里不是这条电路的接口元件（时钟等）跳过
			var d:int = SWIODirection.name_dir(int(build.get("rotation")))
			var key:int = (4 if is_output else 0) + d
			if not groups.has(key):
				groups[key] = {"is_output": is_output, "dir": d, "list": []}
			groups[key]["list"].append(build)
	if groups.is_empty():
		return
	var changed:Array[SWBuildItemDefine] = []
	for key in groups:
		var g:Dictionary = groups[key]
		var list:Array = g["list"]
		# 组内排序：按**几何位置**，不用注册表插入顺序。
		# 注册顺序是「元件被创建的顺序」：手摆时等于放置顺序，但读档时按存档里
		# 的区块/建筑顺序重建，和当初摆放的顺序不是一回事 —— 于是
		# 「保存 → 关掉电路界面 → 重新打开」编号就整体错位（用户反馈的那条）。
		# 位置序是确定的：同一朝向的接口本来就并排摆，横排按 X、竖排按 Y 编号。
		list.sort_custom(_port_order_less.bind(int(g["dir"])))
		for i in list.size():
			var build:SWBuildItemDefine = list[i]
			var want:String = SWIODirection.auto_name(bool(g["is_output"]), int(g["dir"]), i)
			if str(build.get("io_name")) != want:
				build.set("io_name", want)
				changed.append(build)
	# 改名会改网表的接口索引（名字就是接口 key）：变了就让建筑层重建这几条的电路
	if changed.is_empty():
		return
	if circuit_control != null and _get_view() != null:
		var affected:Array = circuit_control.updateBuildCircuit(changed)
		var v := _get_view()
		if v != null:
			v.sw_draw_manager.updataChunks(getNotifyChunkPosArr(changed + affected))

# 同一朝向组的编号次序：
#   1) 先比次序键 port_order（放置顺序，随存档保存，读到哪年都不变）；
#   2) 没有次序键的（-1，例如手写存档/剪贴板副本）退回几何位置：
#      横排（口朝南北）按 X 左→右，竖排（口朝东西）按 Y 上→下；
#   3) 再按另一轴，最后按 id 兜底 —— 全是与「什么时候读进来的」无关的量。
func _port_order_less(a:SWBuildItemDefine, b:SWBuildItemDefine, dir:int) -> bool:
	var oa:int = int(a.get("port_order"))
	var ob:int = int(b.get("port_order"))
	if oa < 0:
		oa = (1 << 30)
	if ob < 0:
		ob = (1 << 30)
	if oa != ob:
		return oa < ob
	var pa:Vector2i = a.buildAxisPos
	var pb:Vector2i = b.buildAxisPos
	var horizontal:bool = (dir == SWDefine.SW_Dir.UP or dir == SWDefine.SW_Dir.DOWN)
	var ka:int = pa.x if horizontal else pa.y
	var kb:int = pb.x if horizontal else pb.y
	if ka != kb:
		return ka < kb
	var sa:int = pa.y if horizontal else pa.x
	var sb:int = pb.y if horizontal else pb.x
	if sa != sb:
		return sa < sb
	return int(a.id) < int(b.id)

# 名称面板里选了新名字 / 选了「自动命名」：重排并重建电路
func apply_port_name(build:SWBuildItemDefine) -> void:
	if build == null:
		return
	_reassign_port_names()
	_mark_circuit_edited()

# 名称面板里点了「旋转 90°」：由建筑层做（要重排同方向编号、重建电路）。
# 返回是否真的转了
func rotate_port(build:SWBuildItemDefine) -> bool:
	if build == null or build.buildDefine == null:
		return false
	if build.bIsToBeRemoved():
		return false
	build.rotOnce()
	_reassign_port_names()
	var v := _get_view()
	if v != null:
		v.sw_draw_manager.updataChunks([SWCommon.GetChunkPos(build.buildAxisPos)])
	_mark_circuit_edited()
	return true

#clk 口的方波半拍间隔：与 set_clock_hz 的推进闸门同口径——
#≤30Hz 档两者都是 1/(2·hz)；>30Hz 档用固定闸门 CLOCK_BATCH_GAP_USEC，
#配合 cycles>1 批量推进（_resolve_clk_slot 认 ExtInput 后 expr 会替它交替写槽）。
#以前写死 IO_HALF_USEC=125000（4Hz），输入口供 clk 的电路调高频率无效。
func _io_half_usec() -> int:
	if _clock_hz <= CLOCK_DISPATCH_HZ:
		return maxi(1, int(round(1000000.0 / (2.0 * _clock_hz))))
	return CLOCK_BATCH_GAP_USEC

#把外部输入里的**钟**口抬/落到方波电平，返回本次真正翻了的输入口（当本轮求值种子）。
#按挂钟时间判定（同 clockBuildArr 的理由）：慢帧不补拍，电平不会被一帧里叠好几下。
#非 clk 的数据位（detect_res_*）跳过：它们由机器人按真实检测结果写，
#在电路场景里拿方波去碰它们只会让解码电路和元件一起乱闪
func _drive_io_inputs(now:int) -> Array[SWBuildItemDefine]:
	var out:Array[SWBuildItemDefine] = []
	if not interface_debug_enabled or io_input_arr.is_empty():
		return out
	if _io_last_usec == 0:
		_io_last_usec = now
		return out
	if now - _io_last_usec < _io_half_usec():
		return out
	_io_last_usec = now
	_io_level = not _io_level
	var lv:int = 1 if _io_level else 0
	for build in io_input_arr.keys():
		if build == null or build.bIsToBeRemoved():
			continue
		if str(build.get("io_name")) != IO_CLOCK_NAME:
			continue
		build.setLevel(lv)
		out.append(build)
	return out

#外部时钟（分屏调试时由机器人节拍驱动）写 clk 口电平：只碰 io_name == "clk" 的输入口，
#真正翻了的口攒成下一次求值的种子。与 _drive_io_inputs 互斥（external_clock 一开，
#那边就不再按挂钟扫方波）。返回本次改动的口数（0 = 没有 clk 口或电平没变）
func apply_clock_level(lv:int) -> int:
	var changed:int = 0
	for build in io_input_arr.keys():
		if build == null or build.bIsToBeRemoved():
			continue
		if str(build.get("io_name")) != IO_CLOCK_NAME:
			continue
		if int(build.level) == lv:
			continue
		build.setLevel(lv)
		_io_pending_seeds.append(build)
		if str(build.get("io_name")) == IO_CLOCK_NAME:
			_io_pending_flipped = true
		changed += 1
	return changed

#分屏调试：把机器人本拍的数据输入位（detect_res_0..7）镜到本场景同名输入接口。
#levels 是 {口名: 0/1}；只写真的变了的，变化的进 _io_pending_seeds，
#随下一个相位一起求值（否则灯要等到下一拍才亮）。返回改动口数
func apply_input_levels(levels:Dictionary) -> int:
	var changed:int = 0
	if levels.is_empty():
		return changed
	for build in io_input_arr.keys():
		if build == null or build.bIsToBeRemoved():
			continue
		var name:String = str(build.get("io_name"))
		#clk 归相位锁管（step_clock_phase），这里不能碰
		if name == IO_CLOCK_NAME or not levels.has(name):
			continue
		var lv:int = 1 if int(levels[name]) != 0 else 0
		if int(build.level) == lv:
			continue
		build.setLevel(lv)
		# 写进来的这一位当场刷显示：接口元件自己的电平不靠求值结果，
		# 只靠 _refresh_io_displays（那是 step_clock_phase 末尾调的）。
		# 分屏里被接管的实体自己驱动右屏相位时不会走 step_clock_phase，
		# 不在这里刷的话「左边时序图 input_west_0 在翻、右边接口一直不动」。
		build.refresh_display_level()
		_io_pending_seeds.append(build)
		changed += 1
	return changed

#分屏调试：把**实体那套仿真**算出来的输出电平镜到本场景同名输出接口（显示用）。
#右屏活电路与实体编译 bundle 是两套仿真，同一个口可能各算各的；时序图看的是实体那份，
#显示也必须以实体为准，否则右侧灯泡/主体和左边对不上。
#levels 是 {口名: 0/1}；缺的口不动（结构刚改出来的新口还没进实体清单）。返回写入口数
func apply_output_levels(levels:Dictionary) -> int:
	var changed:int = 0
	if levels.is_empty():
		return changed
	for build in io_output_arr.keys():
		if build == null or build.bIsToBeRemoved():
			continue
		var name:String = str(build.get("io_name"))
		if not levels.has(name):
			continue
		build.call("set_live_level", int(levels[name]))
		changed += 1
	return changed

#撤掉输出口镜像：显示回到本电路自己的求值结果（离开分屏 / 没有观测对象时用）
func clear_live_outputs() -> void:
	for build in io_output_arr.keys():
		if build != null and not build.bIsToBeRemoved() and build.has_method("clear_live_level"):
			build.call("clear_live_level")

#分屏调试：机器人每来一个相位事件，当场把这一相位算完（不等本场景自己的帧 tick）。
#步进时高/低两相位落在同一帧里，靠帧 tick 只消费得到最后一次写入的电平，
#上升沿那次求值被吃掉——电路看上去一步都不走。
#右侧的时钟元件也在这里翻：一拍「高+低」两相位 = 一个完整方波周期，与 clk 口同口径。
func step_clock_phase(high:bool, single_cycle:bool = false) -> void:
	if not tick_enabled:
		return
	#放置任务 / 删除善后的电路重建是分帧进行的：中间态求值会把电路写坏（与 tick 同一口径）
	if _place_running or _remove_busy:
		return
	if circuit_control == null:
		return
	var clocks:Array[SWBuildItemDefine] = []
	clocks.assign(clockBuildArr.keys())
	for build in clocks:
		build.onPressed(true)
	var seeds:Array[SWBuildItemDefine] = clocks.duplicate()
	apply_clock_level(1 if high else 0)
	seeds.append_array(_io_pending_seeds)
	_io_pending_seeds.clear()
	#外部输入里当钟的口在这一相位翻了 → 这一相位就要整拍推进（含批量）。
	#分屏右屏每相位只有一次 step_clock_phase（没有 tick 的闸门与 _take_cycles），
	#以前这里恒按 cycles=1 求值，clk 由输入口产生的电路在分屏里被定死在相位频率上。
	var io_clock_flipped:bool = _io_pending_flipped
	_io_pending_flipped = false
	#外部时钟驱动的电路（分屏右屏）不一定有名叫 clk 的口（用户电路常叫 input_west_0）：
	#此时没有任何口「变过电平」，但这一相位仍然必须算一次，否则整块电路冻在读档那一刻。
	#普通编辑模式（external_clock == false）不兜底，保持原来的「有变化才算」
	if seeds.is_empty() and external_clock:
		for build in io_input_arr.keys():
			if build != null and not build.bIsToBeRemoved():
				seeds.append(build)
	#两侧都没东西可翻（没有 clk 口、也没有时钟元件）：这一相位无事可做
	if seeds.is_empty():
		return
	#与 tick 同一口径：cull=true 只刷视野内，want_builds=false 不回填 build 数组
	var cycles:int = 1
	#观测模式逐相位驱动：一个相位只算一拍，不能被 _take_cycles 按正式高 clk 批量放大
	if external_clock and io_clock_flipped and not single_cycle:
		cycles = _take_cycles()
	var changedBuilds := circuit_control.buildSignalsChanged(seeds, true, false, cycles)
	phase_steps_total += 1
	_refresh_io_displays()
	refresh_signal_chunks(changedBuilds)

#分屏调试：右侧电路每帧一次的快照同步点（tick 的 external_clock 分支调）。
#「算」交给右侧自己的执行链：有时钟源时 JIT 子线程按 live_debug_hz 连续跑，
#主线程这里只 submit 输入 + poll 最新快照回填显示（与非调试 tick 同一条 buildSignalsChanged）；
#没有时钟源（无 JIT）时这一拍就是主线程算的 1 拍。左侧机器人节拍再快也碰不到这里。
func _live_frame_sync(now:int) -> void:
	#单步模式（左侧暂停）：右屏停自动推进，只由 debug_step_phase 推相位
	if live_debug_paused:
		return
	if not tick_enabled or _place_running or _remove_busy:
		return
	if circuit_control == null:
		return
	#同帧只同步一次（tick 可能被多处调，理由同 _last_tick_frame）
	var frame:int = Engine.get_process_frames()
	if frame == _live_sync_frame:
		return
	_live_sync_frame = frame
	_last_clock_usec = now
	#观测模式：JIT 已停（set_observe_mode 负责），这里用确定的主线程逐相位推进。
	#被接管实体自己在推时（entity_phase_drive）这里不能再插手，否则一拍算两次。
	if observe_mode:
		if entity_phase_drive:
			return
		if not _observe_clock_due(now):
			return
		#一个观测节拍只走**半个周期**（高/低交替），不是同一帧连跑高+低。
		#为什么必须拆开：界面每帧只画一次，一帧里先高后低，最后留在画面上的永远是低相位，
		#所以「clk 直接接灯泡/输出口」的电路在分屏里永远看不到亮——玩家看到的就是
		#「LED 颜色从不变化」。交替相位后一拍高、一拍低，慢放时真的能看到亮灭。
		_observe_phase_high = not _observe_phase_high
		step_clock_phase(_observe_phase_high, true)
		return
	#时钟元件的贴图动画照翻（求值不靠它：JIT submit 里 clk 位本身就是 lo/hi 双份）
	var clocks:Array[SWBuildItemDefine] = []
	clocks.assign(clockBuildArr.keys())
	for build in clocks:
		build.onPressed(true)
	#种子 = 全部输入口：数据位（detect_res_*）是左侧镜过来的真实值，
	#clk 口电平只影响视觉；无 JIT 时由 expr 按 clk_slot 自己交替。
	var seeds:Array[SWBuildItemDefine] = clocks.duplicate()
	for build in io_input_arr.keys():
		if build != null and not build.bIsToBeRemoved():
			seeds.append(build)
	#相位锁攒的种子就地清掉：调试模式下没有相位事件来消费它们，
	#留着只会在下次手动步进时一起冒出来（看起来像多算了一拍）
	_io_pending_seeds.clear()
	_io_pending_flipped = false
	if seeds.is_empty():
		return
	var changedBuilds := circuit_control.buildSignalsChanged(seeds, true, false, 1)
	#把调试频率同步给子线程（值没变时只写一次原子量）
	circuit_control.set_jit_rate(live_debug_hz)
	phase_steps_total += 1
	_refresh_io_displays()
	refresh_signal_chunks(changedBuilds)

#观测自走的限速：按 live_debug_hz 决定这一帧该不该推**半个周期**。
#一个完整方波 = 两次观测节拍（高一次、低一次），所以这里按半周期（1/(2·hz)）节流：
#60Hz 时一帧一次、相位交替；1Hz 时每 0.5 秒换一次电平，肉眼看得到亮灭。
func _observe_clock_due(now:int) -> bool:
	var hz:float = maxf(1.0, live_debug_hz)
	var period_us:int = maxi(1, int(500000.0 / hz))
	if _observe_last_usec == 0:
		_observe_last_usec = now
		return true
	if now - _observe_last_usec < period_us:
		return false
	_observe_last_usec = now
	return true

#进入/退出联调观测模式（双屏壳调用；时序图只动左屏节拍，不碰右屏）。
#进入时停 JIT 子线程：观测要的是「每个相位确定地求值一次」，
#子线程自由跑会和逐相位驱动抢同一份电路状态，画面与实体读到的输出就会错拍。
func set_observe_mode(on: bool) -> void:
	if observe_mode == on:
		return
	observe_mode = on
	_observe_last_usec = 0
	#进入观测从低相位起走：第一次节拍先翻成高，clk 直接驱动的元件先亮一次
	_observe_phase_high = false
	if circuit_control == null or not is_instance_valid(circuit_control):
		return
	if on:
		_observe_prev_jit = circuit_control.jit_runner_enabled
		#双重保险：字段关掉 + 挂起标记，电路重建后也不会偷偷起子线程
		circuit_control.jit_runner_enabled = false
		circuit_control.jit_suspended = true
		circuit_control.stop_jit_runners()
	else:
		circuit_control.jit_suspended = false
		circuit_control.jit_runner_enabled = _observe_prev_jit

#分屏调试：手动步进（左侧暂停后按「单步」/ 或某侧被接管后的相位事件）。
#子线程在跑时主线程直接推相位会与它抢同一份电路状态：先停线程（快照回填 expr），
#再走一次主线程求值——停住的那一相位就是确定结果。
func debug_step_phase(high:bool) -> void:
	if circuit_control == null:
		step_clock_phase(high, true)
		return
	#单步期间临时关掉子线程：step_clock_phase 内部 _jit_runner_for 会懒重建运行器，
	#重建后立刻 poll 到子线程「刚跑完的一拍」（末相位高），把手推的这步顶掉。
	#关掉后走主线程 expr 求值，单步结果是确定的；恢复后下一帧 _live_frame_sync 再懒建
	var had:bool = circuit_control.jit_runner_enabled
	circuit_control.jit_runner_enabled = false
	circuit_control.stop_jit_runners()
	step_clock_phase(high, true)
	circuit_control.jit_runner_enabled = had

#读出外部输出接口的电平并写进它自己的采样槽（元件主体跟着变色）。
#必须在求值之后调：这样点亮的是本拍刚算出来的结果
func _refresh_io_displays() -> void:
	for build in io_input_arr.keys():
		if build != null and not build.bIsToBeRemoved():
			build.refresh_display_level()
	for build in io_output_arr.keys():
		if build != null and not build.bIsToBeRemoved():
			build.refresh_display_level()

# ===== 分屏接管：把「编辑中的活电路」当成实体的仿真源 =====
# 按名字找接口口。重名时取 id 最小的那台（画布上先放的那台），
# 免得「同一个名字两个口」时随机挑到一个没接线的
func find_io_port(name:String, output:bool) -> SWBuildItemDefine:
	var best:SWBuildItemDefine = null
	var arr:Dictionary = io_output_arr if output else io_input_arr
	for build in arr.keys():
		if build == null or build.bIsToBeRemoved():
			continue
		if str(build.get("io_name")) != name:
			continue
		if best == null or int(build.id) < int(best.id):
			best = build
	return best

#接口口名单（排序后给实体层当输入/输出名清单：实体建 dir_outs/dir_ins 时按名字匹配）
func io_port_names(output:bool) -> Array:
	var out:Array = []
	var arr:Dictionary = io_output_arr if output else io_input_arr
	for build in arr.keys():
		if build == null or build.bIsToBeRemoved():
			continue
		out.append(str(build.get("io_name")))
	out.sort()
	return out

#接口口的**实时**电平。输出口读本电路的组合值（readLevel），输入口读被写进来的电平。
#刻意不读 live_level：那是给面板排障看的镜像，拿它当真相就会出现
#「电路里明明是高的，面板却显示低」
func io_port_level(name:String, output:bool) -> int:
	var build:SWBuildItemDefine = find_io_port(name, output)
	if build == null:
		return 0
	if output:
		var comp = build.getCircuitCompoent()
		if comp != null and comp.has_method("readLevel"):
			return 1 if int(comp.call("readLevel")) != 0 else 0
		return 1 if int(build.signal_state) == int(SWDefine.CircuitSignal.HIGH) else 0
	return 1 if int(build.level) != 0 else 0

#写一个输入口：clk 走相位锁那条（会攒进 _io_pending_seeds），其余走 apply_input_levels。
#返回改动的口数
func drive_io_input(name:String, lv:int) -> int:
	if name == IO_CLOCK_NAME:
		return apply_clock_level(1 if lv != 0 else 0)
	return apply_input_levels({name: 1 if lv != 0 else 0})

#活引擎里寄存器锁存值的摘要（时序图 footer 的 Q 用它）：与本电路无关时返回 "-"
func live_reg_text() -> String:
	var build:SWBuildItemDefine = null
	for b in io_output_arr.keys():
		if b != null and not b.bIsToBeRemoved() and b.get("circuit") != null:
			build = b
			break
	if build == null:
		for b in build_manager.getAllBuilds():
			if b != null and not b.bIsToBeRemoved() and b.buildDefine != null \
					and b.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.ONE_BIT_REGISTER:
				build = b
				break
	if build == null or circuit_control == null:
		return "-"
	var circuit = build.get("circuit")
	if circuit == null:
		return "-"
	return circuit_control.reg_q_text_of(circuit)

#本电路里的寄存器元件（按 id 升序）：播种/回写寄存器状态时按同一顺序对齐
func register_builds_of(circuit) -> Array:
	var out:Array = []
	if circuit == null:
		return out
	for build in build_manager.getAllBuilds():
		if build == null or build.bIsToBeRemoved() or build.buildDefine == null:
			continue
		if build.buildDefine.circuit_component_type != SWDefine.CircuitComponentType.ONE_BIT_REGISTER:
			continue
		if build.get("circuit") != circuit:
			continue
		out.append(build)
	out.sort_custom(func(a, b): return int(a.id) < int(b.id))
	return out

#把实体那份 bundle 的寄存器状态播种进本电路（进分屏时用）：
#否则右侧从读档值（多半是 0）起算，实体那边已经跑到第 N 拍了，一进界面就跳变
func seed_circuit_regs(from_bundle) -> int:
	if from_bundle == null or not from_bundle.has_method("snapshot_regs"):
		return 0
	var snap = from_bundle.call("snapshot_regs")
	#多电路（SWCircuitSet）返回的是 Array：这时对不上号，宁可从头算也别写歪
	if not (snap is PackedInt32Array):
		return 0
	var st:PackedInt32Array = snap
	if st.is_empty():
		return 0
	var circuit = _reg_circuit()
	if circuit == null:
		return 0
	var regs:Array = register_builds_of(circuit)
	#数量对不上就整批不写：写歪比复位更难查
	if regs.size() * 2 != st.size():
		return 0
	for i in regs.size():
		var q:int = 1 if int(st[i * 2]) > 0 else 0
		var lc:int = int(st[i * 2 + 1])
		#组件里存的是 CircuitSignal（1=低 2=高）：-1（未对齐）落成 LOW 即可
		regs[i].call("load_state", {
			"q": SWDefine.CircuitSignal.HIGH if q != 0 else SWDefine.CircuitSignal.LOW,
			"clk": SWDefine.CircuitSignal.HIGH if lc > 0 else SWDefine.CircuitSignal.LOW})
	#组件状态改过了，引擎那边还是旧锁存：丢掉后端，让下一次求值按新状态重建
	if circuit_control != null:
		circuit_control.clear_gpu_backend(circuit)
	return regs.size()

#把本电路此刻的寄存器锁存状态读成 bundle 口径（stride2 = [q, last_clk]，q 0/1）。
#退出分屏时回写给实体那份，关闭后接着同一状态跑
func live_reg_snapshot() -> PackedInt32Array:
	var out := PackedInt32Array()
	var circuit = _reg_circuit()
	if circuit == null:
		return out
	for build in register_builds_of(circuit):
		var cir = build.getCircuitCompoent()
		if cir == null:
			continue
		out.append(1 if int(cir.qState) == int(SWDefine.CircuitSignal.HIGH) else 0)
		out.append(1 if int(cir.lastClk) == int(SWDefine.CircuitSignal.HIGH) else 0)
	return out

# 把本电路此刻的「开关/按钮源电平」读成 bundle 源序号口径（每条电路一个数组，
# 序与导出 input_slots 一致）。时钟/外部输入不由右屏开关决定，记 -1 让左侧跳过，
# 避免把左屏自己驱动的 clk/接口电平反向覆盖。分屏开关即时同步用。
func live_source_snapshot() -> Array:
	# 按建筑自带的 circuit 引用分组（不依赖 circuits 登记表：求值/重建期间它可能被清空），
	# 组内顺序 = getAllBuilds 顺序 = 导出 input_slots 顺序。每电路一个 PackedInt32Array。
	var groups: Dictionary = {}
	for b in build_manager.getAllBuilds():
		if b == null or b.bIsToBeRemoved() or b.buildDefine == null:
			continue
		var circuit = b.get("circuit")
		if circuit == null:
			continue
		var comp = b.getCircuitCompoent()
		if comp == null:
			continue
		if not (comp is SWBuildComponentCircuitClockSiggen or comp is SWBuildComponentCircuitSource):
			continue
		var lv: PackedInt32Array = groups.get(circuit, PackedInt32Array())
		if comp is SWBuildComponentCircuitSource and b is SWBuildButton:
			lv.append(int(comp.evaluate()))
		else:
			lv.append(-1)
		groups[circuit] = lv
	return groups.values()


# 把某台物品存着的开关/按钮电平写回本电路的建筑表（进电路界面时用）。
# levels 的序与 live_source_snapshot 完全一致（导出 input_slots 序 = getAllBuilds 序里
# 的源元件序），所以第二趟用同一个遍历顺序对着写；-1 表示「这不是开关决定的」，跳过。
# 写建筑状态而不是直接推电平：拨开关的正常路径就是 build.onPressed + 重新求值，
# 走同一条路右侧的图形电平、纹理、原生后端才会一起更新
func apply_switch_levels(levels: PackedInt32Array) -> int:
	if levels.is_empty():
		return 0
	var k: int = 0
	var changed: Array = []
	for b in build_manager.getAllBuilds():
		if b == null or b.bIsToBeRemoved() or b.buildDefine == null:
			continue
		if not (b is SWBuildButton):
			continue
		var comp = b.getCircuitCompoent()
		if comp == null:
			continue
		if not (comp is SWBuildComponentCircuitSource):
			continue
		if b.get("circuit") == null:
			continue
		if k >= levels.size():
			break
		var want: int = int(levels[k])
		k += 1
		if want < 0:
			continue
		var want_p: bool = want != 0
		if bool(b.pressed) == want_p:
			continue
		b.onPressed(want_p)
		changed.append(b)
	for b in changed:
		var nb: Array = circuit_control.buildSignalChanged(b)
		nb.append(b)
		refresh_signal_chunks(nb)
	return changed.size()


#本场景里「有寄存器的那条电路」：优先输出口所在的电路，否则第一台寄存器所在的电路
func _reg_circuit():
	for b in io_output_arr.keys():
		if b != null and not b.bIsToBeRemoved() and b.get("circuit") != null:
			return b.get("circuit")
	for b in build_manager.getAllBuilds():
		if b != null and not b.bIsToBeRemoved() and b.buildDefine != null \
				and b.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.ONE_BIT_REGISTER:
			return b.get("circuit")
	return null

#电路结构改过了（放置/删除）：记进会话。回机器人场景时据此先把绑着它的机器人停住、
#按最新结构重载电路，电路场景退出时据此把当前结构导出成 .swcir
func _mark_circuit_edited() -> void:
	SESSION.mark_circuit_edited(SESSION.current_save_name)


#按当前建筑表在内存里编一份电路 bundle（不写文件）。分屏改结构后立即同步给选中物品用：
#实体跑的是与 .swcir 绑定时**同一种**编译仿真，时序图不再出现「分屏前后两套结果」。
func compile_current_bundle(save_name: String = ""):
	if build_manager == null:
		return null
	var builds: Array = []
	for build in build_manager.getAllBuilds():
		if build != null and not build.bIsToBeRemoved():
			builds.append(build)
	var nm: String = save_name if not save_name.is_empty() else SESSION.current_save_name
	return CIR_MANAGER.compile_from_builds(nm, builds)

#按当前建筑表重建时钟注册表：加载存档、批量删除后调用
func _rebuild_clock_registry() -> void:
	clockBuildArr.clear()
	io_input_arr.clear()
	io_output_arr.clear()
	for build in build_manager.getAllBuilds():
		if build is SWBuildClockSiggen:
			clockBuildArr[build] = true
		#读档路径：新发的 id 不代表当初的摆放顺序，次序键交给 load_state 从旧名字倒推
		_register_io_port(build, false)
	#读档后也重排一次：旧版本存档里可能留着重复/断号的接口名（放置时没有重排造成的），
	#按「同方向 + 放置顺序」纠正成连续编号，玩家看到的名字与方向才对得上
	_reassign_port_names()

#加载存档后重建隧道配对：addBuild 的 on_idled 依赖放置顺序，
#批量加载时同一对隧道可能互相错过甚至配错，这里按几何位置确定性地重配。
#存档里的 tunnel_pair_id 存的是旧会话 id，加载时不恢复，所以这里面对的是全部隧道。
func _repair_tunnel_pairs(unpaired:Array[SWBuildWireTunnel]) -> void:
	if unpaired.is_empty():
		return
	for t in unpaired:
		#撤销加载期 on_idled 按数组顺序做出的试探配对
		t.pairId = -1
	#左→右、上→下，保证"最近的前方隧道"这一配对结果与加载顺序无关
	unpaired.sort_custom(func(a:SWBuildWireTunnel,b:SWBuildWireTunnel) -> bool:
		return a.buildAxisPos.x < b.buildAxisPos.x if a.buildAxisPos.x != b.buildAxisPos.x else a.buildAxisPos.y < b.buildAxisPos.y)
	for t in unpaired:
		if t.pairId != -1:
			continue
		var dir:int = posmod(t.rotation+1,4)
		var vec:Vector2i = SWDefine.dir_to_vec(dir)*SWDefine.GRID_SIZE
		for dis in SWDefine.MAX_TUNNEL_DIS+1:
			var other := build_manager.getBuild(t.buildAxisPos+vec*(1+dis)) as SWBuildWireTunnel
			if other == null or other == t or other.pairId != -1:
				continue
			#对方引脚必须朝向本隧道，方向不对的继续往前找
			if not other.pinFaces(SWDefine.getAntiDir(dir)):
				continue
			t.pairId = other.id
			other.pairId = t.id
			break
# ===== 临时实验开关：绕过电路，强制所有已加载区块每拍全部翻转并整块重绘 =====
# true  = 渲染压测（电路不驱动建筑，脏率拉满 100%）
# false = 恢复原电路 tick
const RENDER_STRESS := false
var _stressFlip:bool = false

# 性能面板「电路时钟 tick」开关：false 时 tick 整个不执行（时钟不翻、寄存器不锁、
# 不求值、不刷显示），用来分离「电路 tick 吃帧」与「渲染吃帧」两类开销。
# 恢复时 _last_clock_usec 不重置：下一拍按正常间隔继续推进，不会补拍。
var tick_enabled:bool = true

# 移动中是否连求值一起停：true 退回最早的「移动就停 tick」行为（时钟停摆、寄存器不锁）。
# 默认 false = 求值/寄存器照跑，显示回填降档分片（见 SWCircuitControl.display_throttled）。
var pause_tick_while_moving:bool = false

# 把「移动中降档」落到电路控制上。每拍必调（包括早退分支），
# 否则标志残留成 true 会让停下后的显示一直处于分片模式。
func _set_display_throttled(throttled:bool) -> void:
	if circuit_control != null and circuit_control.display_throttled != throttled:
		circuit_control.display_throttled = throttled

func tick(_delta: float,_tick_index:int) -> void:
	#return
	# 实测刷新率结算放在所有早退之前：停拍 / 暂停 / 放置善后期间也要照常结算，
	# 否则读数会冻在停之前的旧值上（面板看起来像在骗人）。
	var now:int = Time.get_ticks_usec()
	_settle_actual_hz(now)
	#相机在动（中键拖动 / 方向键 / 滚轮缩放）：这一拍照常推进电路，但显示回填降档成
	#分片模式（每拍只比 1/MOVING_SLICES 的 net 与门，几拍内全部跟上）。
	#元件状态照常更新：不冻结、不回退，移动中新进视野的区块也会在 2~3 拍内补上正确状态。
	#为什么不直接暂停 tick：暂停会让时钟停摆、寄存器不锁，移动一秒就丢一秒电路时间。
	#放置/删除善后期间强制退回全量（那段时间要看中间结果）。
	var moving:bool = SWCamera2D.is_view_moving()
	var throttle:bool = moving and tick_enabled and not _place_running and not _remove_busy
	#降档标志必须在所有早退之前落定
	_set_display_throttled(throttle)
	if not tick_enabled:
		return
	if external_clock:
		#分屏调试：右侧一切时序都由它自己的执行链负责（见 _live_frame_sync），
		#这里不再按帧自走，也不再被左侧节拍逐相位驱动（两边节奏不同源）
		if live_debug_mode:
			_live_frame_sync(now)
		return
	if moving and pause_tick_while_moving:
		return
	#放置任务 / 删除善后的电路重建是分帧进行的：中间态下跑时钟增量求值会把电路写坏
	if _place_running or _remove_busy:
		return
	var frame:int = Engine.get_process_frames()
	if frame == _last_tick_frame:
		return
	_last_tick_frame = frame
	if _last_clock_usec == 0:
		_last_clock_usec = now
		return
	# 子线程运行器模式：时钟在子线程里自己跑，主线程每帧都读快照回填，
	# 不再走 32Hz 闸门（否则显示只能 30fps 地跳，白白浪费主线程的 60fps）。
	var jit_mode: bool = circuit_control != null and circuit_control.has_jit_runners()
	if not jit_mode and now - _last_clock_usec < clk_gap_usec:
		return
	#不补拍：帧率低于 30 时时钟降到帧率，换来单帧电路开销封顶
	_last_clock_usec = now
	if RENDER_STRESS:
		_stress_render_all()
		return
	var clocks:Array[SWBuildItemDefine] = []
	clocks.assign(clockBuildArr.keys())
	for build in clocks:
		# 子线程接管的电路也照旧翻：时钟元件的贴图/自己那套动画看的是 curSig，
		# 不翻就成了「时钟停摆」。求值不靠它（submit 里 clk 位被强制 lo/hi 双份，
		# 而其它输入没变 → 不会重复提交），所以这里翻不抽。
		build.onPressed(true)
	var seeds:Array[SWBuildItemDefine] = clocks.duplicate()
	#接口调试：给外部输入接口喂方波，这一拍真正翻了的输入口也当本轮求值种子，
	#否则没有时钟的电路在电路场景里一步都不会走。
	#返回值还要拿去记实测刷新率：mcu1124 这类电路的整个时钟就是一个 io_name=="clk"
	# 的外部输入口（没有内置时钟元件），不算它就是永远「-」。
	var io_flipped:Array[SWBuildItemDefine] = _drive_io_inputs(now)
	seeds.append_array(io_flipped)
	# cull=true：这一拍的显示只刷视野内的东西（产品要求）。
	# 视野外的电线与非门不刷显示，视野外且不含寄存器的电路连求值都跳过；
	# 含寄存器的电路看不见也照算，Q 得跟着时钟继续走（计数器不能停在半路）。
	# 第三个参数 want_builds=false：时钟 tick 不读返回值（refresh_signal_chunks 只用
	# dirty net 与信号纹理），没必要每拍把 _notify 里几百上千个组件回填成 build 数组。
	# 第四参数 cycles：高频档（>30Hz）一次批量推进多拍（_expr_advance→run_ticks，整段循环留 C++）；
	# ≤30Hz 一次一拍。非整除频率的零头由 _take_cycles 摊平，不永远少算。
	# 拍数先过单帧预算：100MHz 一次要 333 万拍，不钳住一次就能把整帧（甚至几秒）吃完。
	var cycles:int = _clamp_cycles(_take_cycles())
	_last_cycles = cycles
	if jit_mode:
		circuit_control.set_jit_rate(_clock_hz)
	var eval_t0:int = Time.get_ticks_usec()
	var changedBuilds := circuit_control.buildSignalsChanged(seeds, true, false, cycles)
	var eval_dt:int = Time.get_ticks_usec() - eval_t0
	# 实测刷新率只认「被时钟驱动」的电路真正推进的相位数（半周期）。
	# 不能再用「本次 cycles 是否批量」估：同一 dispatch 里无时钟电路（clk_slot<0）
	# 会把全局批量标志覆盖成 false，读数就掉成 派发频率×半周期——实测 100MHz 显示
	# 15Hz，而每次真实推了 80 个周期（≈2.5kHz），差两个量级。
	# 外部 clk 输入口每翻一次同样是真实跑掉的半周期（见 _drive_io_inputs 的限流）：
	# 内置时钟元件走 dbg_clk_phases，外部 clk 口走 io_flipped，两路时钟源各自相加。
	# 但被运行器接管的电路不能两边都算：它的 clk 口虽然照翻（电平/视觉要正常），
	# 相位已由 runner 的 delta 记入 dbg_clk_phases，再加一次读数就翻倍。
	var io_phase:int = 0
	for b in io_flipped:
		if circuit_control == null or not circuit_control.is_jit_driven(b.get("circuit")):
			io_phase += 1
	var advanced:int = int(circuit_control.dbg_clk_phases) + io_phase
	_hz_ticks += advanced
	# 单拍成本只在批量时测：cycles=1 的 dispatch 含全部后端与回填开销，
	# 拿它当单拍成本会把预算瞬间压到 1-2 拍（实测 clamp 从 92 掉到 2）。
	# 子线程模式下 eval_dt 只剩回填时间，不能当单拍成本（会把预算算大）。
	if not jit_mode and cycles > 1 and advanced > 0:
		_update_cycle_cost(eval_dt, cycles)
	#求值之后才读输出口：点亮的是这一拍刚算出来的结果
	_refresh_io_displays()
	#for build in clocks:
		#build.onPressed(true)
	#changedBuilds = circuit_control.buildSignalsChanged(clocks)
	# LOD 冻结由 shader signalFrozen 统一处理：冻结期间信号纹理照常更新
	#（寄存器不能停），回 LOD0 时立即显示最新电平，无需整屏重染
	refresh_signal_chunks(changedBuilds)

# 每拍翻转全局信号值：直接改写全部已分配 net 的电平并写信号纹理（纯渲染压测）
func _stress_render_all() -> void:
	_stressFlip = not _stressFlip
	var sig:SWDefine.CircuitSignal = SWDefine.CircuitSignal.HIGH if _stressFlip else SWDefine.CircuitSignal.LOW
	var tex:SWSignalTexture = SWSignalTexture.instance
	for net in circuit_control._netById:
		if net != null:
			net.curSignal = sig
			if tex != null:
				tex.set_level(net.netId, sig == SWDefine.CircuitSignal.HIGH)
	if tex != null:
		tex.flush()
#endregion
