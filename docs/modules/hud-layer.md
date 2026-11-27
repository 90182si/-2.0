# 模块：HUD 层（HUD Layer）

## 1. 职责

界面层的"意图出口"与"显示入口"：
- 把玩家的 UI 操作翻译成**意图事件**（选了哪个工具、要存档、要读档、改了 IO 端口名、要旋转端口）；
- 接收**显示命令**（开启/关闭表达式面板、显示/隐藏 IO 命名面板、刷新悬浮求值）；
- 持有工具栏、绑定面板、IO 命名面板、表达式面板等控件。

它**不直接操作**建筑/实体/手持——只表达"玩家想做什么"。

## 2. 依赖

| 依赖 | 方向 | 说明 |
| --- | --- | --- |
| `core/lifecycle/sw_module.gd` | 继承 | `SWHudModule extends SWModule` |
| `core/event_bus/sw_signal_bridge.gd` | 工具 | 信号转发 |
| `core/event_bus/sw_hud_signal_forward.gd` | 契约 | 5 个信号名清单 |
| `build/define/sw_build_tool_catalog.gd` | 调用 | `tool_id_of()` 把定义反查成稳定 ID |
| `core/manager/sw_layer_manager.gd` | 被装配 | 建模块、注入、注册进内核 |
| `SWEventBus` / `SWCommandDispatcher` | 通信 | 唯一对外通道 |

## 3. 文件分布

| 文件 | 角色 |
| --- | --- |
| `hud/modules/sw_hud_module.gd` | 引擎模块（4 条命令 + 信号→事件） |
| `view/hud/sw_hud_layer_system.gd` | 业务系统（6 行信号 + 少量面板控制） |
| `view/hud/sw_hud_layer.gd` / `sw_hud_layer.tscn` | 图层节点 + 场景 |
| `view/hud/sw_robot_hud_layer.gd` | 机器人场景专用 HUD（底栏工具按钮：机器人 / 箱子 / LED / MCU） |
| `core/event_bus/sw_hud_signal_forward.gd` | 5 个信号名清单 |

## 4. 对外接口清单

### 4.1 模块 `SWHudModule`

| 成员 | 说明 |
| --- | --- |
| `attach_system(system) -> bool` | 注入 HUD 层系统 |
| `get_layer_system()` | 取系统（仅装配/调试） |

### 4.2 命令（4 条）

| 命令 ID | args | 语义 |
| --- | --- | --- |
| `HUD_SET_EXPR_ENABLED` | `{enabled: bool}` | 开关表达式面板 |
| `HUD_SHOW_IO_NAME_PANEL` | `{build}` | 显示 IO 命名面板（`build` 为 null 返回 false） |
| `HUD_HIDE_IO_NAME_PANEL` | — | 隐藏 IO 命名面板 |
| `HUD_REFRESH_EXPR` | `{build}` | 刷新悬浮求值（null = 收起） |

> **为什么"通知"也做成命令**：帧内顺序可控、可被拒绝（模块未启动时不报错）、可被记录/撤销。
> 直接调方法的通知会绕过命令系统，破坏"外部只能经分发器"的约定。

### 4.3 发出的事件（意图）

| 事件 | 载荷 | 触发 |
| --- | --- | --- |
| `HUD_TOOL_SELECTED` | `{tool_id: StringName, build_define, source}` | 点了工具栏按钮 |
| `HUD_SAVE_REQUESTED` | `{source}` | 点存档 |
| `HUD_LOAD_REQUESTED` | `{source}` | 点读档 |
| `HUD_IO_NAME_SUBMITTED` | `{build, source}` | 提交了 IO 端口名 |
| `HUD_IO_ROTATE_REQUESTED` | `{build, source}` | 点了端口旋转 |

> **`tool_id` 从哪来**：工具栏按钮名字就是中文资源名（`res/机器人.tres`），没有稳定 ID。
> 所以用 `SWBuildToolCatalog.tool_id_of(define)` 反查。**反查必须走资源路径比对**——
> 曾经的整表 `load()` 会在玩家每次点按钮时刷出 22 条 UID 警告。

## 5. 启停时序

```
未初始化 → start()
             ├─ _install_bridges()（托管时由图层转发）
             ├─ _register_commands()：4 条 HUD_*
             └─ RUNNING
         运行中
             ├─ 玩家点按钮 → 信号 → 桥 → _publish_signal → HUD_* 事件
             └─ 命令 → 处理器 → 系统公开方法（开/关面板）
         → stop()
             ├─ 拆桥
             └─ **刻意不清 UI 状态**（面板可见性 / 表达式文本 / IO 名单保留）
```

> **为什么不清 UI 状态**：再次 `start()` 后若面板全空、IO 名单丢失，玩家会觉得"界面炸了"。
> 停模块的语义是"停止响应"，不是"重置数据"。

## 6. 注意事项（踩过的坑）

1. **`SWEventBus.emit()` 总是传 1 个实参**（`callable.callv([payload])`）。
   订阅回调必须至少有一个形参，否则静默失败。
2. **`get_robot_tool_button()` 在图层上，不在系统上**（`view/hud/sw_robot_hud_layer.gd:169`）。
   系统（`SWHudLayerSystem`）只有信号与面板控制方法。
3. **工具选择是"中文资源名"驱动的**：`_on_sel_tool_pressed(extra_arg_0: String)` 用
   `load("res://res/" + extra_arg_0 + ".tres")`。改名/搬家资源会静默断开工具与定义的对应关系。
4. **`_BRIDGE_SIGNALS` 与 `SWHudSignalForward.LIST` 必须一致**：模块里再抄一份是因为
   `connect` 需要字面量常量，但两处要同步改（清单本身放在契约层，两边 preload 同一份）。

## 7. Mermaid 生命周期流程图

```mermaid
flowchart TD
    subgraph 装配["SWLayerManager"]
        LM["_ready() → _build_modules()<br/>new SWHudModule + attach_system"]
        REG["register_modules_to(kernel)"]
    end

    subgraph 模块["SWHudModule（SWModule）"]
        U0["UNINITIALIZED"]
        START["_on_start()<br/>_install_bridges + _register_commands(4)"]
        RUN["RUNNING"]
        STOPPING["_on_stop()<br/>拆桥（不清 UI 状态）"]
        STOP["STOPPED"]
    end

    subgraph 图层["SWHudLayer"]
        HOOK["_install_module_hooks（call_deferred）"]
    end

    subgraph 总线["SWEventBus"]
        INTENT["HUD_TOOL_SELECTED / HUD_SAVE_REQUESTED<br/>HUD_LOAD_REQUESTED / HUD_IO_NAME_SUBMITTED<br/>HUD_IO_ROTATE_REQUESTED"]
    end

    subgraph 命令["SWCommandDispatcher"]
        CMD["HUD_SET_EXPR_ENABLED / HUD_SHOW_IO_NAME_PANEL<br/>HUD_HIDE_IO_NAME_PANEL / HUD_REFRESH_EXPR"]
    end

    SYS["SWHudLayerSystem<br/>tool_selected / save_requested / load_requested<br/>io_name_changed / io_rotate_requested"]
    CAT["SWBuildToolCatalog.tool_id_of()<br/>（路径比对，不 load）"]
    CONSUMERS["消费方<br/>场景根 / 手持层 / 建筑层"]

    LM --> U0
    LM --> REG
    REG -->|"kernel.start()"| START
    U0 --> START
    START --> RUN
    RUN -->|"publish_event"| INTENT
    INTENT --> CONSUMERS
    RUN -->|"tool_id_of(define)"| CAT
    CMD -->|"dispatch"| RUN
    RUN -->|"调用系统公开方法"| SYS
    SYS -->|"5 个信号"| HOOK
    HOOK -->|"_publish_signal"| RUN
    RUN -->|"stop()"| STOPPING
    STOPPING --> STOP
    STOP -->|"再次 start()"| START

    style RUN fill:#cde,stroke:#369
    style INTENT fill:#fdd,stroke:#a33
    style CMD fill:#ffe,stroke:#aa3
    style CAT fill:#ffd,stroke:#aa3
```