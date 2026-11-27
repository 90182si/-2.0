# ==============================================================================
# 文件：core/command/sw_command_ids.gd
# 用途：命令 ID 常量集中定义（命令系统的"路由表键"）
#
# 依赖：无（纯常量）
#
# 命名格式：<领域>.<对象>.<动词>
#   领域 = build / hold / entity / circuit / save / ui / camera / robot(时钟)
#   动词 = place / remove / select / bind / load / toggle ...
#
# 为什么集中定义：
#   命令 ID 同时被三处引用——命令类（声明自己是谁）、处理器注册处（声明自己处理谁）、
#   外部调用方（dispatch 时指定谁）。集中定义 + 常量引用，保证改名时编译期就能发现。
#
# 新增命令的步骤：
#   1) 在此追加常量；2) 在 core/command/cmd/<领域>/ 下新建命令类继承 SWCommand；
#   3) 在对应业务模块的处理器里注册（见文档「命令系统整体流程」）。
# ==============================================================================
class_name SWCommandIds
extends RefCounted

#region 建筑编辑（build）
## 放置建筑。args: { builds: Array, positions: Array }
const BUILD_PLACE := &"build.place"
## 删除建筑。args: { positions: Array }
const BUILD_REMOVE := &"build.remove"
## 矩形框选。args: { rect: Rect2 }
const BUILD_SELECT_BY_RECT := &"build.select_by_rect"
## 矩形框选取消。args: { rect: Rect2 }
const BUILD_DESELECT_BY_RECT := &"build.deselect_by_rect"
## 清空全部建筑。args: {}
const BUILD_CLEAR := &"build.clear"
## 读取存档数据装载建筑层。args: { save_name: String }
const BUILD_LOAD_SAVE := &"build.load_save"
#endregion

#region 手持区（hold / 剪贴板）
## 把手持内容提交到地图。args: {}
const HOLD_COMMIT := &"hold.commit"
## 旋转手持内容或选区。args: { clockwise: bool }
const HOLD_ROTATE := &"hold.rotate"
## 清空手持区。args: {}
const HOLD_CLEAR := &"hold.clear"
## 切换手持工具。args: { tool: StringName }
const HOLD_SET_TOOL := &"hold.set_tool"
#endregion

#region 电路
## 导出电路文件。args: { save_name: String }
const CIRCUIT_EXPORT := &"circuit.export"
## 装载电路文件。args: { save_name: String }
const CIRCUIT_LOAD := &"circuit.load"
## 删除电路文件。args: { save_name: String }
const CIRCUIT_DELETE := &"circuit.delete"
#endregion

#region 实体
## 绑定实体到电路。args: { entity: RefCounted, circuit_file: String }
const ENTITY_BIND_CIRCUIT := &"entity.bind_circuit"
## 快速推进 IO 到稳定。args: {}
const ENTITY_FAST_FORWARD_IO := &"entity.fast_forward_io"
## 单拍推进。args: { count: int }
const ENTITY_STEP_BEAT := &"entity.step_beat"
## 刷新实体渲染。args: {}
const ENTITY_REFRESH_RENDER := &"entity.refresh_render"
#endregion

#region 时钟（robot tick）
## 暂停节拍。args: {}
const ROBOT_PAUSE := &"robot.pause"
## 继续节拍。args: {}
const ROBOT_RESUME := &"robot.resume"
## 复位时钟。args: {}
const ROBOT_RESET_CLOCK := &"robot.reset_clock"
## 设置周期。args: { period_sec: float }
const ROBOT_SET_PERIOD := &"robot.set_period"
#endregion

#region 存档 / 场景
## 保存游戏。args: { save_name: String }
const SAVE_SAVE := &"save.save"
## 读取游戏。args: { save_name: String }
const SAVE_LOAD := &"save.load"
## 进入分屏。args: {}
const SCENE_ENTER_SPLIT := &"scene.enter_split"
## 退出分屏。args: {}
const SCENE_RETURN_FROM_SPLIT := &"scene.return_from_split"
#endregion