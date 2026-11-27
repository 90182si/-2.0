# 模块改造总清单（架构重构追踪表）

> 本文件是这次重构的**进度与契约中心**：谁改了什么、命令 ID 是谁的、事件载荷长什么样，
> 全部以这里为准。代码里只认 `core/command/sw_command_ids.gd` 与
> `core/event_bus/sw_event_names.gd` 两个枚举，文档负责解释"为什么"。
>
> 更新规则：每完成一个模块，勾选本清单对应行并补链接到该模块文档。

---

## 0. 改造范围与判据

| 项 | 决定 |
| --- | --- |
| 范围 | 用户选定 **B 方案**：全项目骨架 + 四个重点模块深度改造 |
| 重点模块 | `SWRobotTick` / `SWHoldLayerSystem` / `SWBuildLayerSystem` / `SWEntityLayerSystem` |
| 迁移策略 | `git mv` 就地迁移（不留双份），引用同步改写 |
| 回归判据 | **失败用例名集合**必须与重构前基线 263 条逐条对齐（不比 99/190 这类计数） |

## 1. 四个重点模块的改造状态

| # | 模块 | 旧形态 | 新形态 | 状态 |
| --- | --- | --- | --- | --- |
| 1 | 机器人节拍器 | `SWRobotTick extends Node`（415 行，逻辑全在 Node 里） | `SWRobotTick`（Node 外观，转发）+ `SWRobotTickModule extends SWModule`（纯逻辑核心） | ✅ 已完成 [文档](modules/robot-tick.md) |
| 2 | 手持层 | `SWHoldLayerSystem extends SWLayerSystem`（639 行，Godot signal 直连） | 同上 + `SWHoldModule` 包装（命令/事件） | ✅ 已完成 [文档](modules/hold-layer.md) |
| 3 | 建筑层 | `SWBuildLayerSystem extends SWLayerSystem`（1802 行） | 同上 + `SWBuildModule` 包装 | ✅ 已完成 [文档](modules/build-layer.md) |
| 4 | 实体层 | `SWEntityLayerSystem extends SWLayerSystem`（3531 行） | 同上 + `SWEntityModule` 包装 | ✅ 已完成 [文档](modules/entity-layer.md) |
| 5 | HUD 层 | `SWHudLayerSystem extends SWLayerSystem` | 同上 + `SWHudModule` 包装 | ✅ 已完成 [文档](modules/hud-layer.md) |

## 2. 装配层（composition root）

| 件 | 路径 | 作用 |
| --- | --- | --- |
| 引擎引导器 | `core/runtime/sw_engine_bootstrap.gd` | 创建事件总线 / 命令分发器 / 模块注册表 |
| 场景内核 | `core/runtime/sw_scene_kernel.gd` | 挂在场景根下的装配根；子节点靠"向上找 `engine_kernel`"接入 |
| 场景公共部件 | `core/runtime/sw_scene_parts.gd` | 跨场景单例（贴图/对象池）的开关 + 内核定位 |
| 场景脚本 | `scene/robot/sw_robot_scene.gd`、`scene/logic/sw_logic_scene.gd` | `_ready` 里 `_boot_engine_kernel()`；`_exit_tree` 里 `engine_kernel.stop()` |

**设计决定**：内核不放 autoload。理由：分屏时左场景会被搬进 SubViewport 反复进出树，
autoload 生命周期与场景不一致；放场景里则"场景活多久内核活多久"，卸载即停模块，
不会留下僵尸订阅。代价是分屏时存在两份内核（左右各一），这正好符合"两个视口各管各的"。

## 3. 命令契约速查

处理器签名固定：`func(ctx: Dictionary, command: SWCommand) -> bool`，
`ctx = {"event_bus": SWEventBus, "dispatcher": SWCommandDispatcher, "args": Dictionary}`。
`validate(ctx)` 返回非空字符串即拒绝（分发器发 `COMMAND_REJECTED`，不惊动处理器）。

| 模块 | 命令 ID | args |
| --- | --- | --- |
| 节拍器 | `ROBOT_PAUSE` / `ROBOT_RESUME` / `ROBOT_RESET_CLOCK` / `ROBOT_STEP_ONCE` / `ROBOT_RESET_SPEED` | 无 |
| 节拍器 | `ROBOT_SET_PERIOD` | `{period_sec: float}` |
| 手持层 | `HOLD_SET_TOOL` | `{tool: StringName}`（见 `SWBuildToolIds`） |
| 手持层 | `HOLD_ROTATE` / `HOLD_CLEAR` / `HOLD_SET_TUNNEL_MODE` / `HOLD_SET_RECT_SELECT` | `{clockwise: bool}` / `{}` / `{enabled: bool}` / `{enabled: bool}` |
| 建筑层 | `BUILD_PLACE` / `BUILD_REMOVE` | `{builds: Array, positions: Array, replace: bool}` / `{positions: Array}` |
| 建筑层 | `BUILD_SELECT_BY_RECT` / `BUILD_DESELECT_BY_RECT` / `BUILD_CLEAR` / `BUILD_LOAD_SAVE` | `{rect: Rect2}` / `{rect: Rect2}` / `{}` / `{save_name: String}` |
| 实体层 | `ENTITY_SELECT_AT` / `ENTITY_CLEAR_SELECTION` / `ENTITY_SELECT_RECT` | `{grid_pos: Vector2i}` / `{}` / `{rect: Rect2, subtract: bool}` |
| 实体层 | `ENTITY_BIND_CIRCUIT` / `ENTITY_BIND_CIRCUIT_MULTI` | `{entity, circuit_file}` / `{entities: Array, circuit_file: String}` |
| 实体层 | `ENTITY_STEP_BEAT` / `ENTITY_FAST_FORWARD_IO` / `ENTITY_REFRESH_RENDER` | `{count: int}` / `{}` / `{}` |

## 4. 事件契约速查

| 事件 | 载荷 | 发射方 |
| --- | --- | --- |
| `ENTITY_BEAT_PHASE` | `{high: bool, beat: int, slow_scale: float, period_sec: float}` | 节拍器模块 |
| `ENTITY_TICK_STATE_CHANGED` | `{running, period_sec, effective_period_sec, slow_scale, beat}` | 节拍器模块 |
| `HOLD_CLEARED` / `HOLD_TOOL_CHANGED` / `HOLD_HOVER_CHANGED` | `{}` / `{tool}` / `{build}` | 手持层模块 |
| `BUILD_PLACED` / `BUILD_REMOVED` / `BUILD_SELECTION_CHANGED` / `BUILD_JOB_PROGRESS` | 业务载荷 | 建筑层模块 |
| `ENTITY_SELECTED` / `ENTITY_SELECTION_CLEARED` / `ENTITY_SELECTION_MULTI_CHANGED` | `{entity}` / `{}` / `{entities}` | 实体层模块 |
| `MODULE_STARTED` / `MODULE_STOPPED` / `MODULE_START_FAILED` | `{module_id, state[, reason]}` | `SWModule` 基类 |
| `COMMAND_*` | `{command_id, command_name[, owner/reason]}` | 命令分发器 |

## 5. 硬约束（改任何东西之前先读）

1. **`handle_input(event: InputEvent) -> bool` 名称与签名不能动**：
   `test/circuit/test_robot_scene.gd:407/767`、`test_wire_drag_place.gd:313`、
   `test_robot_clipboard.gd:274` 直接调用它。
2. **节点名不能改**：`SWRobotTick`（`test/circuit/test_clock_hz.gd:26`、
   `test_dir_multi_bit.gd:36` 用 `get_node_or_null("SWRobotTick")`）、`SWSceneKernel`。
3. **`class_name SWRobotTick extends Node` 不能丢**：4 个测试 `preload(...).new()` 后直接用。
4. **`signal phase_changed(high: bool)` 必须保留**：`scene/split/sw_split_scene.gd:402-413`
   用 `has_signal("phase_changed")` + `connect`。
5. **`entity_system` 必须保持鸭子类型**：`test/circuit/test_robot_runtime.gd:462-630` 注入假对象。
6. 新增 `class_name` 后**必须**跑一次 `godot --headless --path . --editor --quit-after 600`
   刷新全局类缓存，否则 headless 测试报"找不到类型"。
7. 一次性脚本（`extends SceneTree` + `--script`）必须自己 `quit()`，否则挂住不退出。

## 6. 待办

- [x] 目录迁移 + 引用改写
- [x] 事件总线 / 命令系统 / 模块生命周期 / 注册表 / 引导器
- [x] 契约层：事件名、命令 ID、工具 ID/目录、payload 助手、函数式命令基类
- [x] 节拍器模块化（Node 外观 + SWModule 核心）
- [x] 场景内核接入（机器人场景 / 逻辑场景）
- [x] 手持层模块化
- [x] 建筑层模块化
- [x] HUD 层模块化
- [x] 实体层模块化
- [x] 统一信号桥 `SWSignalBridge`（解决 `Callable.bind()` 参数错位）
- [x] 逐模块文档 + Mermaid 生命周期图（`docs/modules/`，7 份）
- [x] 整体架构文档（总架构图 / 依赖图 / 命令系统流程 / 目录清单）→ [overview.md](overview.md)
- [x] 回归判定方法文档 → [regression-method.md](regression-method.md)
- [x] 一键对照脚本 → `tools/util/sw_regression_diff.ps1`
- [x] 全量回归对比基线（同条件重跑：**NEW = 0**，见 §8）
- [x] 修复迁移遗留的 57 处 `.uid` 引用失配（15 个脚本，真实故障，见 §8.1）
- [x] 目录对齐到目标结构（`core/event_bus`、`core/lifecycle`、顶层 `entity/ circuit/ build/ hold/ hud/`）
- [x] 搬迁脚本带 tar 备份 + 引用复核（`tools/util/sw_move_dir.ps1`、`sw_verify_refs.ps1`）
- [x] 测试隔离：状态文件路径运行时解析、分屏壳释放顺序、样本缺失时 pending
- [x] 全量回归复核（同条件、隔离存档）：**NEW = 0**，见 §8.2

## 7. 提交记录

| 提交 | 内容 |
| --- | --- |
| `8e72886` | 建立事件总线 / 命令系统 / 模块生命周期骨架 + 自检脚本 |
| `9675686` | 按领域分层迁移全部业务脚本与场景，修复 autoload uid 失效 |
| `be12dab` | 修正迁移后遗留的 ext_resource 文本路径 |
| `2599559` | 节拍器模块化 + 场景内核装配 + 回归修复 |
| `f4e06f7` | 建筑层模块化 + 手持/建筑层托管模式信号转发桥 |
| `ed6e05c` | HUD 层模块化 + 统一信号桥（修 `bind` 参数错位与托管标记查错对象） |
| `7681a49` | 实体层模块化 + 场景根改走事件总线 + 7 份模块文档 |
| `854ea7c` | 整体架构文档 + 回归方法论 + 一键对照脚本 + 修复 57 处 `.uid` 引用失配 |
| `b81e907` | 补齐编辑器回写写入的残留 `.uid` 引用（6 个场景） |
| `a9ea9f7` | 目录对齐：`core/event → core/event_bus`、`core/module → core/lifecycle` |
| `e831f32` | 状态文件路径改为运行时解析（修 `DSH_TEST_SAVE_DIR` 失效）+ 测试隔离修复 |
| `2729dea` | 目录对齐：`domain/*` 归并为顶层 `build/ hold/ hud/ entity/ circuit/` |
| `(本提交)` | 文档路径同步：overview / 模块文档 / 待办清单

## 8. 回归判据说明（**重要**）

原始判据是「与 `fail_baseline.txt` 的 263 条逐条对齐」。经核查，这份 263 条名单
与唯一干净基线日志 `.scratch/baseline.log`（Passing 543 / Failing 99，可提取 99 条）
**不是同一次运行的产物**：

- 263 条里有 176 条在 `baseline.log` 中根本没有失败；
- `baseline.log` 中失败的 12 条（含 `test_save_roundtrip`、
  `test_persistence_roundtrip`、`test_scene_state_roundtrip_keeps_boxes`、
  `test_bitbatch_native_matches_gdscript`、`test_color_parity_cull_on_off` 等）
  不在 263 条里。

因此改用**同条件对照**：用 `git worktree` 拉基线 commit、同样的
`DSH_TEST_SAVE_DIR` 沙箱、同样的命令跑一遍全量，再与当前日志做失败名差集。
方法细节与踩坑见 [regression-method.md](regression-method.md)、
脚本见 `tools/util/sw_regression_diff.ps1`。

### 8.1 最终回归结论

| 日志 | 代码 | Passing | Failing | 唯一失败名 | `invalid UID` |
| --- | --- | --- | --- | --- | --- |
| `.scratch/base_full.log` | `6046702`（基线，同沙箱） | 575 | 65 | 64 | 0 |
| `.scratch/nowA.log` | 重构后，UID 未修 | 498 | 145 | 132 | 2896 |
| `.scratch/nowB.log` | 重构后 + 修复 UID | **589** | 53 | 54 | **0** |

**差集：NEW = 0 / GONE = 10 → 零回归。**

`nowA` 里那 74 条"新增失败"绝大多数是 `.uid` 侧车失配造成的假失败
（Godot 每次加载资源都打 `invalid UID ... using text path instead`，
GUT 把警告计入 "Unexpected Errors" 直接判失败）。根因在迁移提交
`9675686`：`git mv` 搬文件时删掉了旧 `.uid`，编辑器为新路径重新生成了
不同的 UID，而 15 个脚本、57 处 `.tscn`/`.tres` 引用仍写着旧值。
已按侧车真实值全部回写，`invalid UID` 计数归零。

`GONE = 10` 不算功劳（多为时序抖动）；通过数比基线多 14 条同样不计入判据。

### 8.2 目录对齐后的复核（当前 HEAD）

目录对齐（`a9ea9f7`、`2729dea`）与测试隔离修复（`e831f32`）之后，用同一套方法
再对一次：

| 日志 | 代码 | Passing | Failing | 唯一失败名 |
| --- | --- | --- | --- | --- |
| `.scratch/baseB.log` | `b81e907`（基线，同沙箱） | 530 | 105 | 104 |
| `.scratch/nowJ.log` | 目录对齐后 | 577 | 61 | 61 |

**差集：NEW = 0 / GONE = 43。**

对齐过程中另修掉一个真实缺陷：`SWEntityLayerSystem.STATE_PATH` /
`SWRobotScene.VIEW_STATE_PATH` 被当作默认参数在**编译期**固化成
`user://saves/...`，导致 `DSH_TEST_SAVE_DIR` 对它们完全无效——测试会读走
玩家真实存档里的 126 台实体。改为运行时解析（`state_path()` / `view_state_path()`）
后，`test_robot_scene` 单文件从 49/21 变为 68/2（基线 53/17，NEW = 0）。

已知仍会偶发的一条：`test_build_io_debug.test_tick_drives_input_and_lights_output`
依赖场景首轮的区块烘焙完成后再看下一个 tick；基线实跑 6 次里红 4 次，
属既有 flaky（测试已改为"等到电平真的翻转、最多 8 帧"，不再固定帧数）。
