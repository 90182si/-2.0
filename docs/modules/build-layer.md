# 模块：建筑层（Build Layer）

## 1. 职责

电路场景的"建筑表"持有者。它管的是**地图上那些不会自己动的东西**：门电路、电线、开关、
时钟、寄存器、输入输出接口、MCU。
- 维护建筑表 `build_manager`，负责放置 / 擦除 / 选中 / 复制粘贴 / 存档加载；
- 跑电路求值循环（`tick`）：按时钟推相位、把 IO 电平灌进电路、把电路输出写回端口；
- 维护时钟元件注册表（`clockBuildArr`）与 IO 端口表（`io_input_arr` / `io_output_arr`）；
- 大任务分帧执行（放置/删除/加载），并上报进度事件。

**它不认识实体层、不认识手持层的鼠标状态。**

## 2. 依赖

| 依赖 | 方向 | 说明 |
| --- | --- | --- |
| `core/module/sw_module.gd` | 继承 | `SWBuildModule extends SWModule` |
| `core/event/sw_signal_bridge.gd` | 工具 | 信号转发 |
| `core/event/sw_build_signal_forward.gd` | 契约 | `[edit_build_requested, source_state_changed]` |
| `core/event/sw_event_names.gd` | 契约 | 订阅 `BUILD_PLACE` 等 7 条请求事件 |
| `core/command/sw_command_ids.gd` | 契约 | 11 条 `BUILD_*` 命令 |
| `domain/build/sw_build_manager.gd` | 内部 | 建筑表（被本层层系统持有） |
| `domain/circuit/sw_circuit_control.gd` | 内部 | 电路求值控制 |
| `domain/circuit/sw_circuit_clipboard.gd` | 内部 | 剪切板 |
| `SWEventBus` / `SWCommandDispatcher` | 通信 | 唯一对外通道 |

## 3. 文件分布

| 文件 | 角色 |
| --- | --- |
| `view/build/modules/sw_build_module.gd` | 引擎模块（命令 + 信号→事件 + 7 条请求事件订阅） |
| `view/build/sw_build_layer_system.gd` | 业务系统（1802 行） |
| `view/build/sw_build_layer.gd` | 图层节点（托管转发钩子） |
| `core/event/sw_build_signal_forward.gd` | 2 个信号名清单 |
| `domain/build/sw_build_manager.gd` | 建筑表 |
| `domain/build/define/sw_build_tool_ids.gd` / `sw_build_tool_catalog.gd` | 工具 ID 契约与翻译 |

## 4. 对外接口清单

### 4.1 模块 `SWBuildModule`

| 成员 | 说明 |
| --- | --- |
| `attach_system(system) -> bool` | 注入建筑层系统 |
| `get_layer_system()` | 取系统（仅装配/调试） |
| `is_job_running() -> bool` | 是否有分帧任务在跑 |
| `is_clipboard_busy() -> bool` | 剪切板是否忙 |
| `get_selection_count() -> int` | 当前选中数 |

### 4.2 命令（11 条）

| 命令 ID | args | 语义 |
| --- | --- | --- |
| `BUILD_PLACE` | `{builds, positions, replace}` | 批量放置 |
| `BUILD_REMOVE` | `{positions}` | 批量擦除 |
| `BUILD_SELECT_BY_RECT` | `{rect, subtract}` | 框选 |
| `BUILD_DESELECT_BY_RECT` | `{rect}` | 取消框选（Ctrl 拖） |
| `BUILD_CLEAR` | — | 清空全部建筑 |
| `BUILD_PASTE` | — | 粘贴（Ctrl+V） |
| `BUILD_COPY_SELECTION` | — | 复制（Ctrl+C，选中 0 个返回 false） |
| `BUILD_CUT_SELECTION` | — | 剪切（Ctrl+X） |
| `BUILD_DELETE_SELECTION` | — | 删除选中（Delete） |
| `BUILD_CLICK_AT` | `{grid_pos: Vector2i}` | 点击某格（按钮按下去 / 开关翻转 / 打开 IO 命名面板） |
| `BUILD_LOAD_SAVE` | `{data: Dictionary}` | 加载存档（分帧，上报进度） |

### 4.3 订阅的请求事件（7 条）

| 事件 | 调用的系统方法 |
| --- | --- |
| `BUILD_PLACE` | `on_hold_idle_builds(builds, positions, replace)` + 发 `BUILD_SELECTION_CHANGED` |
| `BUILD_REMOVE` | `on_hold_remove_builds(positions)` |
| `BUILD_SELECT_RECT` | `on_select_by_rect(rect)` |
| `BUILD_DESELECT_RECT` | `on_deselect_by_rect(rect)` |
| `HOLD_PLACE_ENDED` | `on_place_drag_ended()` |
| `HOLD_ERASE_ENDED` | `on_erase_drag_ended()` |
| `HOLD_CLEARED` | `on_drag_ended()` |

### 4.4 发出的事件

| 事件 | 载荷 |
| --- | --- |
| `BUILD_SELECTION_CHANGED` | `{count, source}` |
| `BUILD_JOB_PROGRESS` | `{percent, text, source}` |
| `CIRCUIT_PORT_EDIT_REQUESTED` | `{build, source}`（请求打开 IO 命名面板） |
| `CIRCUIT_SOURCE_STATE_CHANGED` | `{}`（开关/按钮状态变了，需要重算） |
| `BUILD_PLACED` / `BUILD_REMOVED` / `CIRCUIT_STRUCTURE_EDITED` | 业务载荷 |

## 5. 启停时序

```
未初始化 → start()
             ├─ _install_bridges()（托管时由图层转发）
             ├─ _register_commands()：11 条 BUILD_*
             ├─ listen 7 条请求事件
             └─ RUNNING
         运行中
             ├─ 事件/BUILD_PLACE → on_hold_idle_builds → 分帧放置 → BUILD_SELECTION_CHANGED
             └─ tick(delta) 推电路相位（**热路径直连，不走命令**）
         → stop()
             ├─ 拆桥 + 退订 7 条事件
             └─ **不清空建筑表**（地图数据不该因停模块消失）
```

## 6. 注意事项（踩过的坑）

1. **不订阅自己发的事件**。请求用 `BUILD_PLACE` / `BUILD_REMOVE` / `BUILD_SELECT_RECT`，
   完成通知用 `BUILD_PLACED` / `BUILD_SELECTION_CHANGED` / `BUILD_JOB_PROGRESS`——
   **两组名字分开**，循环依赖在结构上就不可能发生。
2. **`BUILD_*_RECT` 与 `BUILD_SELECT_RECT` 是三种不同的东西**：`_BY_RECT` 是命令，
   `BUILD_SELECT_RECT` 是事件。混用会编译不过或静默无响应。
3. **`CIRCUIT_PORT_EDIT_REQUESTED` 是"请求"不是"调用"**：建筑层不认识 HUD，
   只能发事件让 HUD 自己去开面板。
4. **热路径不要改走命令**：`tick()` 里的电路求值每秒几十次，走命令会掉帧。
   命令只用于"玩家操作"这类低频入口。
5. **工具选择走中文资源名、无稳定 ID**，所以新增了 `SWBuildToolIds` + `SWBuildToolCatalog`
   做 ID ↔ 定义翻译，且反查用**资源路径比对**、不 `load()`（否则 22 条 UID 警告会污染测试）。

## 7. Mermaid 生命周期流程图

```mermaid
flowchart TD
    subgraph 装配["SWLayerManager"]
        LM["_ready() → _build_modules()<br/>new SWBuildModule + attach_system"]
        REG["register_modules_to(kernel)"]
    end

    subgraph 模块["SWBuildModule（SWModule）"]
        U0["UNINITIALIZED"]
        START["_on_start()<br/>_install_bridges + _register_commands + listen×7"]
        RUN["RUNNING"]
        STOPPING["_on_stop()<br/>拆桥 + 退订（不清建筑表）"]
        STOP["STOPPED"]
    end

    subgraph 图层["SWBuildLayer"]
        HOOK["_install_module_hooks（call_deferred）"]
        FWD["_forward_publish(key, a, b, c)"]
    end

    subgraph 总线["SWEventBus"]
        REQ["请求：BUILD_PLACE / BUILD_REMOVE<br/>BUILD_SELECT_RECT / BUILD_DESELECT_RECT<br/>HOLD_PLACE_ENDED / HOLD_ERASE_ENDED / HOLD_CLEARED"]
        DONE["完成：BUILD_SELECTION_CHANGED<br/>BUILD_JOB_PROGRESS / BUILD_PLACED / BUILD_REMOVED<br/>CIRCUIT_PORT_EDIT_REQUESTED / CIRCUIT_SOURCE_STATE_CHANGED"]
    end

    subgraph 命令["SWCommandDispatcher"]
        CMD["BUILD_PLACE / REMOVE / SELECT_BY_RECT / DESELECT_BY_RECT<br/>BUILD_CLEAR / PASTE / COPY / CUT / DELETE_SELECTION<br/>BUILD_CLICK_AT / LOAD_SAVE"]
    end

    SYS["SWBuildLayerSystem<br/>build_manager（建筑表）<br/>circuit_control（求值）<br/>clockBuildArr / io_input_arr / io_output_arr"]
    PROD["SWBuildToolCatalog<br/>（工具 ID ↔ 定义，路径比对不 load）"]

    LM --> U0
    LM --> REG
    REG -->|"kernel.start()"| START
    U0 --> START
    START --> RUN
    START -->|"订阅"| REQ
    REQ -->|"事件到达"| RUN
    RUN -->|"调用系统方法"| SYS
    RUN -->|"任务进度 / 选中变化"| DONE
    DONE --> PROD
    CMD -->|"dispatch"| RUN
    HOOK --> FWD
    FWD --> RUN
    SYS -->|"edit_build_requested / source_state_changed"| HOOK
    RUN -->|"stop()"| STOPPING
    STOPPING -->|"退订 7 条 + 拆桥"| STOP
    STOP -->|"再次 start()"| START

    style RUN fill:#cde,stroke:#369
    style REQ fill:#fdd,stroke:#a33
    style DONE fill:#fdd,stroke:#a33
    style CMD fill:#ffe,stroke:#aa3
    style SYS fill:#dfd,stroke:#393
```