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

# region 模块生命周期（由 core/module/sw_module.gd 基类统一发射）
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
# endregion

# region 存档 / 场景
## 存档完成。载荷：{save_name: String}
const SAVE_COMPLETED := &"save.completed"
## 存档已载入。载荷：{save_name: String}
const SAVE_LOADED := &"save.loaded"
## 场景模式切换（编辑/仿真/分屏）。载荷：{mode: String}
const SCENE_MODE_CHANGED := &"scene.mode_changed"
# endregion