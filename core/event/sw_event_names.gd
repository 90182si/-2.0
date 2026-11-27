# ==============================================================================
# 文件：core/event/sw_event_names.gd
# 用途：全局事件名常量（事件总线的"主题"）
#
# 依赖：无（纯常量，可被任意模块引用，但**只读**）
#
# 设计要点：
#   1. 事件名 = 领域 + 动作，全部用 StringName（&"..."）字面量，避免运行时字符串
#      比较开销，也让拼写错误能被静态检索到。
#   2. 事件名集中在这里定义，是因为它同时被「发布方」和「订阅方」引用：
#      如果两边各写一份字符串，改名时极易漏改，形成静默失效的订阅。
#   3. 命名分层（点号分隔）：
#        <领域>.<对象>.<已发生的事>
#      例如 build.placed / entity.beat / command.rejected。
#      **只描述"已经发生的事实"，不写祈使句**（不要 build.place）：
#      祈使动作属于命令系统（core/command），事件只负责通知"结果"。
#   4. 本文件不注册任何监听，也不持有状态，属于"契约常量"而不是模块。
#
# 扩展方式：
#   新增事件时在对应领域小节追加常量，并在 docs/modules/ 下对应模块文档里登记
#   （谁发布、谁订阅、payload 结构）。
# ==============================================================================
class_name SWEventNames
extends RefCounted

#region 生命周期：模块启停
## 模块已成功启动。payload: { module_id: StringName }
const MODULE_STARTED := &"module.started"
## 模块已成功停止。payload: { module_id: StringName }
const MODULE_STOPPED := &"module.stopped"
## 模块启动失败。payload: { module_id: StringName, reason: String }
const MODULE_START_FAILED := &"module.start_failed"
#endregion

#region 命令系统
## 命令开始执行。payload: { command_id: StringName, command_name: String }
const COMMAND_DISPATCHED := &"command.dispatched"
## 命令执行成功。payload: { command_id: StringName, command_name: String, result: Variant }
const COMMAND_COMPLETED := &"command.completed"
## 命令被拒绝（未执行）。payload: { command_id: StringName, command_name: String, reason: String }
const COMMAND_REJECTED := &"command.rejected"
## 命令执行抛错或返回失败。payload: { command_id: StringName, command_name: String, reason: String }
const COMMAND_FAILED := &"command.failed"
## 命令撤销成功。payload: { command_id: StringName, command_name: String }
const COMMAND_UNDONE := &"command.undone"
## 命令入队。payload: { command_id: StringName, command_name: String, queue_size: int }
const COMMAND_ENQUEUED := &"command.enqueued"
#endregion

#region 输入
## 原始输入事件（总线不处理，仅用于模块间解耦转发）。payload: { event: InputEvent, view: Node }
const INPUT_EVENT := &"input.event"
## 输入被某模块消费后的通知（用于互斥、调试面板）。payload: { event: InputEvent, consumer: StringName }
const INPUT_CONSUMED := &"input.consumed"
#endregion

#region 视图与相机
## 视口范围变化（缩放/平移后的可见矩形）。payload: { view_rect: Rect2, speed: Vector2 }
const VIEW_RECT_CHANGED := &"view.rect_changed"
#endregion

#region 建筑
## 建筑放置完成。payload: { builds: Array, positions: Array }
const BUILD_PLACED := &"build.placed"
## 建筑删除完成。payload: { positions: Array }
const BUILD_REMOVED := &"build.removed"
## 建筑选中集合变化。payload: { count: int }
const BUILD_SELECTION_CHANGED := &"build.selection_changed"
## 电路结构被修改（需要重新导出/重绑）。payload: { save_name: String }
const CIRCUIT_STRUCTURE_EDITED := &"circuit.structure_edited"
#endregion

#region 实体（机器人/箱子/灯）
## 实体被选中（单击）。payload: { entity: RefCounted }
const ENTITY_SELECTED := &"entity.selected"
## 实体选择被清空。payload: {}
const ENTITY_SELECTION_CLEARED := &"entity.selection_cleared"
## 多选变化。payload: { entities: Array }
const ENTITY_SELECTION_MULTI_CHANGED := &"entity.selection_multi_changed"
## 请求把实体绑定到电路文件。payload: { entity: RefCounted, circuit_file: String }
const ENTITY_CIRCUIT_BIND_REQUESTED := &"entity.circuit_bind_requested"
## 批量绑定请求。payload: { entities: Array, circuit_file: String }
const ENTITY_CIRCUIT_BIND_MULTI_REQUESTED := &"entity.circuit_bind_multi_requested"
## 节拍相位变化（上升沿/下降沿）。payload: { high: bool }
const ENTITY_BEAT_PHASE := &"entity.beat_phase"
## 机器人节拍暂停/继续状态变化。payload: { running: bool }
const ENTITY_TICK_STATE_CHANGED := &"entity.tick_state_changed"
#endregion

#region 存档/Session
## 存档写入成功。payload: { save_name: String }
const SAVE_COMPLETED := &"save.completed"
## 存档读取完成。payload: { save_name: String }
const SAVE_LOADED := &"save.loaded"
## 场景切换意图（进分屏/退回全屏）。payload: { mode: StringName }
const SCENE_MODE_CHANGED := &"scene.mode_changed"
#endregion