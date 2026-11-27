# 模块：实体层（Entity Layer）

## 1. 职责

机器人场景的"活物"持有者。它管的是**会随时间变化的东西**：机器人、箱子、LED、MCU。
- 维护实体表与占格表，负责放置 / 擦除 / 选中 / 框选 / 复制粘贴；
- 响应节拍器的每个半拍：`step_beat_high()` / `step_beat_low()`，推进每台机器人的电路求值；
- 批量快进（I/O 快进 / 仿射快进 / 链式快进）与脏块增量渲染；
- 机器人与电路文件的绑定（`bind_circuit`）、运行计时面板数据源；
- 存档落盘 / 读盘（`user://saves/_robot_scene.json`）。

它是四个重点模块里最大的一个（系统 3531 行），也是最热的一个（每秒几十次）。

## 2. 依赖

| 依赖 | 方向 | 说明 |
| --- | --- | --- |
| `core/module/sw_module.gd` | 继承 | `SWEntityModule extends SWModule` |
| `core/event/sw_signal_bridge.gd` | 工具 | 信号转发 |
| `core/event/sw_entity_signal_forward.gd` | 契约 | `[entity_selected, selection_cleared, selection_multi_changed, entities_changed]` |
| `core/command/sw_command_ids.gd` | 契约 | 19 条 `ENTITY_*` 命令（`ENTITY_STEP_BEAT` 刻意不注册） |
| `core/event/sw_payload.gd` | 工具 | ctx.args 安全取值 |
| 节拍器（**反向**） | 被调用 | 节拍器持系统对象，直接调 `step_beat_high/low` —— 这是**热路径直连**，不经命令 |
| 手持层系统（单向） | 弱引用 | `entity_system.hold_system = hold_system`，只用来问 `is_hold_empty()` |
| `SWEventBus` / `SWCommandDispatcher` | 通信 | 唯一对外通道 |

## 3. 文件分布

| 文件 | 角色 |
| --- | --- |
| `domain/entity/modules/sw_entity_module.gd` | 引擎模块（19 条命令 + 5 条事件订阅 + 信号→事件） |
| `domain/entity/sw_entity_layer_system.gd` | 业务系统（3531 行，全项目的热路径中心） |
| `domain/entity/sw_entity_layer.gd` | 图层节点（托管转发钩子） |
| `domain/entity/actions/*` | 行为表（`ACTION_KIND_IDS`、移动/旋转掩码） |
| `domain/entity/detector/*` | 检测器 |
| `core/event/sw_entity_signal_forward.gd` | 4 个信号名清单 |

## 4. 对外接口清单

### 4.1 模块 `SWEntityModule`

| 成员 | 说明 |
| --- | --- |
| `attach_system(system) -> bool` | 注入实体层系统 |
| `get_layer_system()` | 取系统（仅装配/调试） |
| `get_entity_count() -> int` | 实体数 |
| `get_selection_count() -> int` | 选中数 |
| `get_timing_entity()` | 计时面板当前对象 |

### 4.2 命令（19 条）

| 命令 ID | args | 语义 |
| --- | --- | --- |
| `ENTITY_PLACE` | `{builds, positions, replace}` | 放置（喂给 `on_hold_idle_builds`） |
| `ENTITY_REMOVE_AT` | `{positions}` | 擦除 |
| `ENTITY_CLEAR_ALL` | — | 清空实体 |
| `ENTITY_SELECT_AT` | `{grid_pos: Vector2i}` | 点选 |
| `ENTITY_SET_SELECTED` | `{entity}` | 指定选中 |
| `ENTITY_CLEAR_SELECTION` | — | 清空选中 |
| `ENTITY_SELECT_RECT` | `{rect: Rect2, subtract: bool}` | 框选 |
| `ENTITY_SET_BOX_SELECT_GATE` | `{enabled: bool}` | 框选闸门（手持非空时关） |
| `ENTITY_COPY_SELECTION` / `CUT_SELECTION` / `DELETE_SELECTION` / `PASTE_CLIPBOARD` | — | 编辑操作 |
| `ENTITY_BIND_CIRCUIT` | `{entity, circuit_file}` | 单台绑定电路 |
| `ENTITY_BIND_CIRCUIT_MULTI` | `{entities, circuit_file}` | 整批绑定 |
| `ENTITY_FAST_FORWARD_IO` | `{count: int}` | 手动快进 |
| `ENTITY_SAVE_STATE` / `ENTITY_LOAD_STATE` | `{path: String}` | 存取档 |
| `ENTITY_REFRESH_RENDER` | — | 全量重绘 |
| `ENTITY_GET_AT` | `{grid_pos}` | 查询（结果以 `ENTITY_QUERIED` 事件回报） |

> **`ENTITY_STEP_BEAT` 刻意不注册**：单拍推进是节拍器的职责（`ROBOT_STEP_ONCE`）。
> 两个模块抢同一个 ID 会打破"一个 ID 只有一个处理器"的约定。

### 4.3 订阅的事件（5 条）

| 事件 | 动作 |
| --- | --- |
| `ENTITY_PLACE_REQUESTED` | `on_hold_idle_builds(builds, positions, replace)` + 发 `ENTITY_LIST_CHANGED` |
| `ENTITY_REMOVE_REQUESTED` | `on_hold_remove_builds(positions)` + 发 `ENTITY_LIST_CHANGED` |
| `ENTITY_HOLD_CLEARED` | 丢掉粘贴携带的电路绑定残值 |
| `ENTITY_CIRCUIT_BIND_REQUESTED` | 绑定单台 |
| `ENTITY_CIRCUIT_BIND_MULTI_REQUESTED` | 整批绑定 |

### 4.4 发出的事件

| 事件 | 载荷 |
| --- | --- |
| `ENTITY_SELECTED` | `{entity, source}` |
| `ENTITY_SELECTION_CLEARED` | `{source}` |
| `ENTITY_SELECTION_MULTI_CHANGED` | `{entities, source}` |
| `ENTITY_LIST_CHANGED` | `{count, source}` |
| `ENTITY_QUERIED` | `{grid_pos, entity}` |

## 5. 启停时序

```
未初始化 → start()
             ├─ _register_commands()：19 条 ENTITY_*
             ├─ _install_bridges()（托管时由图层转发）
             ├─ listen 5 条事件
             └─ RUNNING
         运行中
             ├─ 热路径：节拍器直接调 step_beat_high/low（不经命令、不经总线）
             ├─ 事件：ENTITY_PLACE_REQUESTED 等 → 系统方法
             └─ 命令：玩家操作 → 系统方法
         → stop()
             ├─ 拆桥 + 退订 5 条事件
             └─ **不清实体表、不释放渲染资源**（重开要瞬间恢复）
```

## 6. 注意事项（踩过的坑，全部真实发生过）

1. **不要加"是不是自己发的"自环守卫**。
   `_on_place_requested` 里曾写 `if payload.get("source") == SWModuleIds.HOLD_LAYER: return`，
   而本文件**没有 preload `sw_module_ids.gd`** → 求值异常 → **吞掉所有落子请求**（机器人放不出来，
   且不报错）。实际上不存在自环：托管模式下图层负责转发、模块不直连；非托管模式下模块是
   "收到系统信号 → 发事件"，不会转回系统。
2. **`ENTITY_PLACE_REQUESTED` 与 `BUILD_PLACE` 是两条独立事件**，由手持层同时发出。
   实体层只订阅前者。若改成订阅 `BUILD_PLACE`，实体层就认识了"建筑"这个概念。
3. **`ENTITY_SET_BOX_SELECT_GATE` 的参数必须能读出来**。
   曾经因为分发器只认 `dispatch()` 的第二个形参，`SWCommandBase.new(id, name, {args})`
   里的参数被忽略，闸门恒为 `true`（手持工具时仍能框选）。修复见
   `sw_command_dispatcher.dispatch/enqueue` 的参数合并。
4. **订阅回调的形参个数必须 ≥ 1**。
   `SWEventBus.emit()` 用 `callable.callv([payload])` 投递，**总是带 1 个实参**。
   无参函数订阅会因"实参过多"失败，且 GDScript 不会中断其他逻辑——症状是"订阅挂了但没声音"。
5. **测试必须带沙箱存档目录**：`$env:DSH_TEST_SAVE_DIR='res://test/data/saves_sandbox/'`。
   否则 `load_state()` 的默认路径 `user://saves/_robot_scene.json` 会把玩家真实存档
   （本例 112 led + 14 mcu = 126 个实体）载入，所有数量断言全错。
6. **实体层用 `resource_path` 判定类型而不是 `is`**：`core/manager/sw_layer_manager.gd` 用它
   识别实体层，避免装配层（core）反向 import 领域层（domain）。

## 7. Mermaid 生命周期流程图

```mermaid
flowchart TD
    subgraph 装配["SWLayerManager"]
        LM["_ready() → _build_modules()<br/>new SWEntityModule + attach_system"]
        REG["register_modules_to(kernel)"]
    end

    subgraph 模块["SWEntityModule（SWModule）"]
        U0["UNINITIALIZED"]
        START["_on_start()<br/>_register_commands(19) + _install_bridges + listen×5"]
        RUN["RUNNING"]
        STOPPING["_on_stop()<br/>拆桥 + 退订（不清实体表）"]
        STOP["STOPPED"]
    end

    subgraph 图层["SWEntityLayer"]
        HOOK["_install_module_hooks（call_deferred）"]
    end

    subgraph 总线["SWEventBus"]
        REQ["ENTITY_PLACE_REQUESTED / ENTITY_REMOVE_REQUESTED<br/>ENTITY_HOLD_CLEARED<br/>ENTITY_CIRCUIT_BIND_REQUESTED / _MULTI"]
        DONE["ENTITY_SELECTED / ENTITY_SELECTION_CLEARED<br/>ENTITY_SELECTION_MULTI_CHANGED<br/>ENTITY_LIST_CHANGED / ENTITY_QUERIED"]
    end

    subgraph 命令["SWCommandDispatcher"]
        CMD["ENTITY_PLACE / REMOVE_AT / CLEAR_ALL<br/>SELECT_AT / SET_SELECTED / CLEAR_SELECTION / SELECT_RECT<br/>SET_BOX_SELECT_GATE / COPY / CUT / DELETE / PASTE<br/>BIND_CIRCUIT(_MULTI) / FAST_FORWARD_IO<br/>SAVE_STATE / LOAD_STATE / REFRESH_RENDER / GET_AT"]
    end

    TICK["SWRobotTickModule（节拍器）"]
    SYS["SWEntityLayerSystem（3531 行）<br/>实体表 / 占格表 / 脏块 / 批量快进"]
    HOLD["SWHoldLayerSystem<br/>（只用来问 is_hold_empty）"]
    SCENE["sw_robot_scene.gd<br/>（订阅 ENTITY_SELECTED 弹绑定面板）"]

    LM --> U0
    LM --> REG
    REG -->|"kernel.start()"| START
    U0 --> START
    START --> RUN
    START -->|"订阅"| REQ
    REQ -->|"事件到达"| RUN
    RUN -->|"发出"| DONE
    DONE --> SCENE
    CMD -->|"dispatch"| RUN
    HOOK -->|"_publish_signal"| RUN
    SYS -->|"entity_selected 等 4 个信号"| HOOK
    TICK -->|"热路径直连（不经命令/总线）<br/>step_beat_high / step_beat_low"| SYS
    RUN -->|"驱动"| SYS
    SYS -.->|"单向弱引用"| HOLD
    RUN -->|"stop()"| STOPPING
    STOPPING --> STOP
    STOP -->|"再次 start()"| START

    style RUN fill:#cde,stroke:#369
    style REQ fill:#fdd,stroke:#a33
    style DONE fill:#fdd,stroke:#a33
    style CMD fill:#ffe,stroke:#aa3
    style SYS fill:#dfd,stroke:#393
    style TICK fill:#fed,stroke:#a63
```