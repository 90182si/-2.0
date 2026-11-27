class_name SWBuildToolIds extends RefCounted

# ==========================================================================
# 建筑工具 ID 登记表（"玩家手上拿的是什么"）
#
# 用途：
#   HUD 的工具栏、命令系统的 HOLD_SET_TOOL、以及建筑层的元件工厂三方约定同一套
#   工具 ID。改造前这条链路靠"直接把 SWBuildDefine 资源对象传下去"打通，
#   命令式调用（脚本、快捷键、回放）没法人手构造一个 .tres，因此补一层稳定的
#   字符串 ID → 资源路径的映射（SWBuildToolCatalog）。
#
# 依赖：无（纯常量容器）。
#
# 与 SWBuildDefine 的关系：
#   ID 只是"查表用的钥匙"，真正决定行为（旋转、电路类型、渲染）的仍是
#   .tres 里的 SWBuildDefine。改元件数值只需要改资源，不用动这里。
#   唯一要同步的是"新增了一类元件"——那时在下面加一行 + 在 catalog 里补路径。
#
# 命名：`<类别>`，全小写，避免和 buildName（中文，写进存档 JSON）耦合。
# ==========================================================================

const NONE := &"none"
const BUTTON := &"button"
const LED := &"led"
const NOT := &"not"
const WIRE_A := &"wire_a"
const WIRE_B := &"wire_b"
const WIRE_BRIDGE := &"wire_bridge"
const WIRE_CROSS := &"wire_cross"
const SWITCH := &"switch"
const WIRE_TUNNEL := &"wire_tunnel"
const CLOCK := &"clock"
const REGISTER_1BIT := &"register_1bit"
const EXT_INPUT := &"ext.input"
const EXT_OUTPUT := &"ext.output"
const EXT_OUTPUT_MOVE := &"ext.output_move"
const EXT_OUTPUT_ROTATION := &"ext.output_rotation"
# 机器人场景的实体工具（实体层认这四个）
const ROBOT := &"robot"
const BOX := &"box"
const MCU := &"mcu"
