@tool
class_name SWEventNames
extends RefCounted
## ---------------------------------------------------------------------------
## 用途
##   全局事件名（话题）集中定义处。所有模块 `emit` / `listen` 的话题都必须来自本文件，
##   不允许在业务代码里写字面量字符串——那样改名会变成全项目搜索，且拼错没有任何提示。
##
## 依赖
##   无。本文件只放常量，不 preload 任何脚本，任何层都能安全引用。
##
## 命名规范
##   `<领域>.<对象>.<已发生的事>`，例如 `entity.beat.phase`。
##   - 全部小写 + 点号分隔，取值用 `StringName`（比较不走字符串哈希，热路径开销更低）；
##   - **只描述"发生了什么"**，不写祈使句。`build.placed` 是事实；`place.build` 是命令，
##     命令应该走 `SWCommandIds`，不要造同名事件把两套机制搅在一起。
##
## 设计理由
##   事件总线（SWEventBus）用 StringName 作 key，不做编译期校验；把名字集中到常量里，
##   就等于给总线加了一份"手写的 schema"。配合 `describe()` 可以在运行时列出全部订阅，
##   排查"谁在监听这个事件"时不必翻全项目。
## ---------------------------------------------------------------------------

# region 模块生命周期（由 core/lifecycle/sw_module.gd 基类统一发射）
## 模块启动成功。载荷：{module_id: StringName, state: int}
const MODULE_STARTED := &"module.started"
## 模块已停止（含主动 stop 与场景卸载）。载荷：{module_id: StringName, state: int}
const MODULE_STOPPED := &"module.stopped"
## 模块启动失败并回滚。载荷：{module_id: StringName, state: int, reason: String}
const MODULE_START_FAILED := &"module.start_failed"
# endregion

# region 命令系统（由 core/command/sw_command_dispatcher.gd 统一发射）
## 命令即将执行。载荷：{command_id, command_name, owner}
const COMMAND_DISPATCHED := &"command.dispatched"
## 命令执行成功。载荷：{command_id, command_name}
const COMMAND_COMPLETED := &"command.completed"
## 命令被拒绝（无处理器 / validate 未通过）。载荷：{command_id, command_name, reason}
const COMMAND_REJECTED := &"command.rejected"
## 命令执行失败（处理器返回 false，或处理器已失效）。载荷：{command_id, command_name, reason}
const COMMAND_FAILED := &"command.failed"
## 命令被撤销。载荷：{command_id, command_name}
const COMMAND_UNDONE := &"command.undone"
## 命令已入队（异步调度，等 drain 才执行）。载荷：{command_id, command_name, queue_size}
const COMMAND_ENQUEUED := &"command.enqueued"
# endregion

# region 输入
## 原始输入事件送达。载荷：{event: InputEvent}
## 注意：输入仍走 SWLayer.handle_input 的同步路径（既有测试直接调它），
## 本事件是给"旁路观察者"（录制、统计、宏）用的，不参与 handled 判定。
const INPUT_EVENT := &"input.event"
## 某个模块消费掉了输入。载荷：{layer: StringName}
const INPUT_CONSUMED := &"input.consumed"
# endregion

# region 视图 / 相机
## 相机可视矩形变化。载荷：{rect: Rect2, speed: Vector2}
const VIEW_RECT_CHANGED := &"view.rect_changed"
# endregion

# region 建筑层
## 建筑已放置。载荷：{builds: Array, positions: Array, replace: bool}
const BUILD_PLACED := &"build.placed"
## 建筑已移除。载荷：{positions: Array}
const BUILD_REMOVED := &"build.removed"
## 选中集合变化。载荷：{count: int}
const BUILD_SELECTION_CHANGED := &"build.selection_changed"
## 后台任务进度（粘贴/删除/读档分片）。载荷：{text: String, percent: float}
const BUILD_JOB_PROGRESS := &"build.job_progress"
## 请求按「模板 × 格子」放置一批建筑（由手持层发出，建筑层或实体层执行）。
## 载荷：{builds: Array, positions: Array, replace: bool, source: StringName}
##
## 说明：这条事件与「实体层放置机器人」是同一条通道——手持层发，谁认领谁执行。
## 之所以不在名字里写 layer：放置的消费者随场景而变（电路场景是建筑层，
## 机器人场景是实体层），事件名如果绑死了消费者，换个场景就得改手持层。
const BUILD_PLACE := &"build.place"
## 请求按格子批量移除建筑。载荷：{positions: Array, source: StringName}
const BUILD_REMOVE := &"build.remove"
## 请求框选建筑（矩形选择，加选）。载荷：{rect: Rect2, source: StringName}
const BUILD_SELECT_RECT := &"build.select_rect"
## 请求框选建筑（矩形选择，减选）。载荷：{rect: Rect2, source: StringName}
const BUILD_DESELECT_RECT := &"build.deselect_rect"
## 左键点到了接口元件（外部输入/输出），请求打开"端口名称编辑面板"。
## 载荷：{build: SWBuildItemDefine, source: StringName}
##
## 为什么是"请求"而不是"直接调 HUD"：名称面板是 HUD 的职责，建筑层不该认识 HUD。
## 建筑层只声明"玩家想编辑这个元件的名字"，由 HUD 模块订阅并弹面板。
const CIRCUIT_PORT_EDIT_REQUESTED := &"circuit.port_edit_requested"
# endregion

# region 电路
## 电路结构被编辑（需要导出存档）。载荷：{}
const CIRCUIT_STRUCTURE_EDITED := &"circuit.structure_edited"
## 端口改名。载荷：{build, name: String}
const CIRCUIT_PORT_RENAMED := &"circuit.port_renamed"
## 源级状态（按钮/开关）变化，界面需要刷新。载荷：{}
const CIRCUIT_SOURCE_STATE_CHANGED := &"circuit.source_state_changed"
# endregion

# region 手持层
## 手持内容被清空（右键取消 / 放置完成 / 换工具）。载荷：{}
const HOLD_CLEARED := &"hold.cleared"
## 当前手持工具变化。载荷：{tool: StringName}
const HOLD_TOOL_CHANGED := &"hold.tool_changed"
## 鼠标悬停的建筑变化。载荷：{build}
const HOLD_HOVER_CHANGED := &"hold.hover_changed"
## 手持层开始了一次拖拽（放置连刷 / 擦除连刷）。载荷：{kind: StringName}
const HOLD_DRAG_STARTED := &"hold.drag_started"
## 手持层结束了一次拖拽。载荷：{kind: StringName}
const HOLD_DRAG_ENDED := &"hold.drag_ended"
## 一次放置拖拽结束（松手）。载荷：{}
##
## 与 HOLD_DRAG_ENDED 的区别：那边是「按住-松开」的机械事件（擦除也会发），
## 这边专门表达"这一批放置已经全部提交完，可以开始求值电路了"。
## 建筑层用它决定何时把推迟的电路求值一次性做掉。
const HOLD_PLACE_ENDED := &"hold.place_ended"
## 一次擦除拖拽结束（松手）。载荷：{}
const HOLD_ERASE_ENDED := &"hold.erase_ended"
# endregion

# region 实体层
## 单个实体被选中。载荷：{entity}
const ENTITY_SELECTED := &"entity.selected"
## 选中被清空。载荷：{}
const ENTITY_SELECTION_CLEARED := &"entity.selection_cleared"
## 多选集合变化。载荷：{entities: Array}
const ENTITY_SELECTION_MULTI_CHANGED := &"entity.selection_multi_changed"
## 请求给单个实体绑定电路。载荷：{entity, circuit_file: String}
const ENTITY_CIRCUIT_BIND_REQUESTED := &"entity.circuit_bind_requested"
## 请求批量绑定电路。载荷：{entities: Array, circuit_file: String}
const ENTITY_CIRCUIT_BIND_MULTI_REQUESTED := &"entity.circuit_bind_multi_requested"
## 节拍相位。载荷：{high: bool, beat: int, slow_scale: float, period_sec: float}
## 这是"世界时间在走"的唯一权威信号：右侧分屏的 clk 就靠它镜像。
const ENTITY_BEAT_PHASE := &"entity.beat.phase"
## 节拍器状态变化（暂停/恢复/改周期/降频）。载荷：{running, period_sec, effective_period_sec, slow_scale, beat}
const ENTITY_TICK_STATE_CHANGED := &"entity.tick_state_changed"
## 实体列表变化（增删）。载荷：{count: int}
const ENTITY_LIST_CHANGED := &"entity.list_changed"
## 请求：把手持层的一批模板落成实体（机器人场景）。
## 载荷：{builds: Array, positions: Array, replace: bool, source}
##
## 与 BUILD_PLACE 分开的原因同 ENTITY_PLACE 命令：**消费方不同**。电路场景的建筑层
## 只订阅 BUILD_PLACE，机器人场景的实体层只订阅 ENTITY_PLACE，两边各自认领自己的
## 语义，不需要在处理器里判断"我现在是哪个场景"——这是把场景差异挡在装配层的做法。
const ENTITY_PLACE_REQUESTED := &"entity.place_requested"
## 请求：擦除指定格子上的实体。载荷：{positions: Array, source}
const ENTITY_REMOVE_REQUESTED := &"entity.remove_requested"
## 请求：手持层被清空（拖拽结束/换工具）。载荷：{source}
## 实体层据此丢掉"粘贴携带的绑定电路"残值。
const ENTITY_HOLD_CLEARED := &"entity.hold_cleared"
## 只读查询结果（ENTITY_GET_AT 命令用）。载荷：{grid_pos: Vector2i, entity}
## 用事件而不是命令返回值回传，是因为命令的返回值只有成功/失败两态；
## 查询结果属于"结果数据"，走事件既不改命令契约，也让订阅方各取所需。
const ENTITY_QUERIED := &"entity.queried"
# endregion

# region 存档 / 场景
## 存档完成。载荷：{save_name: String}
const SAVE_COMPLETED := &"save.completed"
## 存档已载入。载荷：{save_name: String}
const SAVE_LOADED := &"save.loaded"
## 场景模式切换（编辑/仿真/分屏）。载荷：{mode: String}
const SCENE_MODE_CHANGED := &"scene.mode_changed"
# endregion

# region HUD 层
## 玩家在工具栏点选了某个建筑工具（托盘里的 .tres）。
## 载荷：{tool_id: StringName, build_define: SWBuildDefine, source}
## tool_id 由 SWBuildToolCatalog 反查得到；找不到对应 ID 时为 SWBuildToolIds.NONE，
## 消费方应忽略而不是报错 —— 允许美术直接在 res/ 里加新工具而不必先改枚举。
const HUD_TOOL_SELECTED := &"hud.tool_selected"
## 玩家点了存档按钮。载荷：{source}
const HUD_SAVE_REQUESTED := &"hud.save_requested"
## 玩家点了读档按钮。载荷：{source}
const HUD_LOAD_REQUESTED := &"hud.load_requested"
## 玩家在接口面板里给元件改名提交了。载荷：{build: SWBuildItemDefine, source}
##
## 注意：这里只是"用户提交了改名这个意图"，真正改网表的是电路（CIRCUIT_RENAME_PORT 命令）。
## HUD 不知道电路存在，电路也不必知道 HUD 存在，两者只共享这个文件名。
const HUD_IO_NAME_SUBMITTED := &"hud.io_name_submitted"
## 玩家在接口面板里点了旋转端口。载荷：{build: SWBuildItemDefine, source}
const HUD_IO_ROTATE_REQUESTED := &"hud.io_rotate_requested"
# endregion
