@tool
class_name SWCommandIds
extends RefCounted
## ---------------------------------------------------------------------------
## 用途
##   全局命令 ID 集中定义处。所有"外部想改变某个模块状态"的操作都必须封装成命令，
##   用这里的 ID 经 SWCommandDispatcher 下发；模块内部的私有方法不对外。
##
## 依赖
##   无。只放常量。
##
## 三条铁律（改动前必读）
##   1. **ID 永不改名、永不复用**。ID 会被写进撤销栈、日志、录制回放，改名等于破坏历史。
##      要改语义就新增一个 ID，把旧的标 `@deprecated` 保留一版。
##   2. **外部只能经分发器**。禁止 `some_system.internal_place()` 这种直连；模块之间的
##      调用也只能是"派命令"或"发事件"。
##   3. **args 的键只增不改语义**。旧的键必须一直保持原有含义，新参数一律新增键并给默认值。
##
## 处理器签名（固定，不允许重载）
##   func(ctx: Dictionary, command: SWCommand) -> bool
##   ctx = {"event_bus": SWEventBus, "dispatcher": SWCommandDispatcher, "args": Dictionary}
##   返回 false = 执行失败（分发器会发 COMMAND_FAILED 并回滚撤销栈记账）。
##   `validate(ctx)` 返回非空字符串 = 前置条件不满足，分发器直接发 COMMAND_REJECTED，
##   不惊动处理器——这是"便宜的前置检查"与"真正的执行"分开的标准做法。
##
## 设计理由
##   命令对象（SWCommand 子类 / SWCommandBase 通用壳）承载参数与撤销语义，分发器只管
##   路由与记账，模块只管实现。三者分离后，撤销/回放/网络同步都能在分发器一层完成，
##   不需要每个模块各写一遍。
## ---------------------------------------------------------------------------

# region 建筑层（建筑放置/删除/选择/读档）
## 放置建筑。args: {builds: Array, positions: Array, replace: bool}
const BUILD_PLACE := &"build.place"
## 删除指定位置的建筑。args: {positions: Array}
const BUILD_REMOVE := &"build.remove"
## 框选。args: {rect: Rect2}
const BUILD_SELECT_BY_RECT := &"build.select_by_rect"
## 取消框选。args: {rect: Rect2}
const BUILD_DESELECT_BY_RECT := &"build.deselect_by_rect"
## 清空所有建筑。
const BUILD_CLEAR := &"build.clear"
## 载入存档。args: {save_name: String}
const BUILD_LOAD_SAVE := &"build.load_save"
## 粘贴剪贴板。
const BUILD_PASTE := &"build.paste"
## 删除选中。
const BUILD_DELETE_SELECTION := &"build.delete_selection"
## 复制选中。
const BUILD_COPY_SELECTION := &"build.copy_selection"
## 剪切选中。
const BUILD_CUT_SELECTION := &"build.cut_selection"
## 点击某个格子的建筑（按钮/开关/接口）。args: {grid_pos: Vector2i}
const BUILD_CLICK_AT := &"build.click_at"
# endregion

# region 手持层
## 提交手持内容。args: {}（手持内容由模块自己持有）
const HOLD_COMMIT := &"hold.commit"
## 旋转手持。args: {clockwise: bool}（默认 true；false = 逆时针，隧道模式下用）
const HOLD_ROTATE := &"hold.rotate"
## 清空手持。
const HOLD_CLEAR := &"hold.clear"
## 切换手持工具。args: {tool: StringName}（取值见 SWBuildToolIds）
const HOLD_SET_TOOL := &"hold.set_tool"
## 隧道模式开关。args: {enabled: bool}
const HOLD_SET_TUNNEL_MODE := &"hold.set_tunnel_mode"
## 框选开关（编辑场景要开，机器人场景要让给实体层）。args: {enabled: bool}
const HOLD_SET_RECT_SELECT := &"hold.set_rect_select"
## 安装预先准备好的手持渲染数据。args: {draw_data, shadow_data, make_visible: bool}
const HOLD_INSTALL_PREPARED := &"hold.install_prepared"
## 直接设置手持建筑集合。args: {builds: Array, center: Vector2}
const HOLD_SET_BUILDS := &"hold.set_builds"
# endregion

# region 电路
## 导出电路。args: {save_name: String}
const CIRCUIT_EXPORT := &"circuit.export"
## 载入电路。args: {save_name: String}
const CIRCUIT_LOAD := &"circuit.load"
## 删除电路文件。args: {save_name: String}
const CIRCUIT_DELETE := &"circuit.delete"
## 给接口元件改名。args: {build: SWBuildItemDefine, name: String}
##
## 为什么归 CIR_ 组而不是 BUILD_ 组：改名会改变端口编号与网表，是**电路结构**改动，
## 由电路负责重建；建筑层只持有元件对象。分组按"谁负责执行"划，不按"改的是谁"划。
const CIRCUIT_RENAME_PORT := &"circuit.rename_port"
## 旋转接口元件的端口朝向。args: {build: SWBuildItemDefine}
const CIRCUIT_ROTATE_PORT := &"circuit.rotate_port"
# endregion

# region 实体层
## 单个实体绑定电路。args: {entity, circuit_file: String}
const ENTITY_BIND_CIRCUIT := &"entity.bind_circuit"
## 批量绑定。args: {entities: Array, circuit_file: String}
const ENTITY_BIND_CIRCUIT_MULTI := &"entity.bind_circuit_multi"
## 快速快进 IO。args: {}
const ENTITY_FAST_FORWARD_IO := &"entity.fast_forward_io"
## 单拍推进。args: {count: int}
const ENTITY_STEP_BEAT := &"entity.step_beat"
## 重刷全部渲染。
const ENTITY_REFRESH_RENDER := &"entity.refresh_render"
## 点击选中。args: {grid_pos: Vector2i}
const ENTITY_SELECT_AT := &"entity.select_at"
## 指定实体选中。args: {entity, additive: bool}
const ENTITY_SET_SELECTED := &"entity.set_selected"
## 清空选中。
const ENTITY_CLEAR_SELECTION := &"entity.clear_selection"
## 矩形选中。args: {rect: Rect2, subtract: bool}
const ENTITY_SELECT_RECT := &"entity.select_rect"
## 复制选中实体。
const ENTITY_COPY_SELECTION := &"entity.copy_selection"
## 剪切选中实体。
const ENTITY_CUT_SELECTION := &"entity.cut_selection"
## 删除选中实体。
const ENTITY_DELETE_SELECTION := &"entity.delete_selection"
## 粘贴剪贴板里的实体。
const ENTITY_PASTE_CLIPBOARD := &"entity.paste_clipboard"
## 手持落子：把一批模板落成实体。args: {builds: Array, positions: Array, replace: bool}
##
## 为什么和 BUILD_PLACE 分成两个 ID：两者载荷一模一样，但**执行者不同**——
## 电路场景由建筑层执行，机器人场景由实体层执行。命令 ID 的分组按"谁负责执行"划，
## 场景在装配时只注册自己那一侧的模块，于是同一个事件可以被正确地投递给不同的执行者。
const ENTITY_PLACE := &"entity.place"
## 擦除实体。args: {positions: Array}
const ENTITY_REMOVE_AT := &"entity.remove_at"
## 清空全部实体（危险操作，需显式下发）。
const ENTITY_CLEAR_ALL := &"entity.clear_all"
## 按网格坐标取实体（只读查询，便于脚本/测试断言）。args: {grid_pos: Vector2i}
const ENTITY_GET_AT := &"entity.get_at"
## 存档到默认路径。args: {path: String（可选）}
const ENTITY_SAVE_STATE := &"entity.save_state"
## 从默认路径读档。args: {path: String（可选）}
const ENTITY_LOAD_STATE := &"entity.load_state"
## 框选闸门开关（手持非空时不许框选）。args: {enabled: bool}
const ENTITY_SET_BOX_SELECT_GATE := &"entity.set_box_select_gate"
# endregion

# region 机器人节拍器
## 暂停发拍。
const ROBOT_PAUSE := &"robot.pause"
## 恢复发拍。
const ROBOT_RESUME := &"robot.resume"
## 清零累计时间。
const ROBOT_RESET_CLOCK := &"robot.reset_clock"
## 设置节拍周期。args: {period_sec: float}
const ROBOT_SET_PERIOD := &"robot.set_period"
## 单拍步进（先暂停再走一拍）。
const ROBOT_STEP_ONCE := &"robot.step_once"
## 解除自适应降频（slow_scale 归 1）。
const ROBOT_RESET_SPEED := &"robot.reset_speed"
# endregion

# region 存档 / 场景
## 存档。args: {save_name: String}
const SAVE_SAVE := &"save.save"
## 读档。args: {save_name: String}
const SAVE_LOAD := &"save.load"
## 进入分屏。
const SCENE_ENTER_SPLIT := &"scene.enter_split"
## 退出分屏。
const SCENE_RETURN_FROM_SPLIT := &"scene.return_from_split"
# endregion

# region HUD 层
## 右上角「建筑信息」表达式面板开关。args: {enabled: bool}
const HUD_SET_EXPR_ENABLED := &"hud.set_expr_enabled"
## 弹出接口元件改名面板。args: {build: SWBuildItemDefine}
const HUD_SHOW_IO_NAME_PANEL := &"hud.show_io_name_panel"
## 收起接口元件改名面板。args: {}
const HUD_HIDE_IO_NAME_PANEL := &"hud.hide_io_name_panel"
## 刷新右上角悬浮表达式面板。args: {build: SWBuildItemDefine}（build 为 null 即收起）
##
## 为什么 HUD 的"通知"也做成命令而不是事件：HUD 只负责显示，刷新面板是外部主动
## 下发的一次动作（谁触发就谁负责下发），入队后天然获得"帧内顺序 + 可被拒绝 + 可被
## 记录"三个好处；只有 HUD 主动产生的"用户意图"才走事件（见 SWHudModule 的发声部分）。
const HUD_REFRESH_EXPR := &"hud.refresh_expr"
# endregion