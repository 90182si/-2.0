# 整体架构

> 本文是重构后的全局视图。单个模块的细节见 [`docs/modules/`](../modules/)。
> 改造过程与逐项状态见 [`refactor-plan.md`](refactor-plan.md)。
> 回归怎么判定（含沙箱、差集口径、`.uid` 排查）见 [`regression-method.md`](regression-method.md)。

## 1. 设计目标

| 目标 | 落地手段 |
| --- | --- |
| 低耦合 | 模块之间**禁止直接互调**，只经事件总线（通知）与命令系统（指令）通信 |
| 可独立启停 | 每个模块实现 `start()/stop()`，自带状态标记，重复启停无害 |
| 可观测 | 全部生命周期/命令/事件都有 `SWEventNames` 里的固定名字，便于调试面板与日志 |
| 可扩展 | 新增模块只要 `extends SWModule` + 注册进装配层，不改任何既有模块 |
| 向后兼容 | 既有 400+ 公开方法、既有 GUT 用例、节点名与信号名一律保留 |

## 2. 分层

```
┌──────────────────────────────────────────────────────────────┐
│ 场景层 scene/          SWRobotScene / SWLogicScene / SWSplitScene │
│                        （装配根：建内核、连事件、下发命令）        │
├──────────────────────────────────────────────────────────────┤
│ 视图层 view/           Map / Hold / Build / HUD 四个图层          │
│                        图层只做「画 + 收输入」，信号由钩子转成事件 │
├──────────────────────────────────────────────────────────────┤
│ 领域层 circuit/ entity/ build/ hold/ hud/                        │
│                        （电路求值 / 机器人主控LED / 建筑元件 /     │
│                          手持层模块 / HUD 层模块，均为顶层目录）   │
├──────────────────────────────────────────────────────────────┤
│ 渲染层 render/         atlas / draw / texture                    │
├──────────────────────────────────────────────────────────────┤
│ 内核层 core/           event_bus / command / lifecycle / runtime │
│                        manager / system / registry / contract    │
├──────────────────────────────────────────────────────────────┤
│ 数据层 data/           constants（SWDefine）/ save / session      │
└──────────────────────────────────────────────────────────────┘
```

**依赖方向只能从上往下**。内核层不 import 视图层与领域层（装配层 `core/manager/sw_layer_manager.gd` 例外——它是"装配者"，用 `resource_path` 字符串判定类型而不用类型，避免反向编译依赖）。

## 3. 总架构图

```mermaid
flowchart TB
    subgraph SCENE["场景层 scene/"]
        RS["SWRobotScene<br/>机器人场景根"]
        LS["SWLogicScene<br/>电路场景根"]
        SS["SWSplitScene<br/>分屏壳"]
    end

    subgraph KERNEL["内核层 core/runtime"]
        K["SWSceneKernel<br/>装配根（NODE_NAME=SWSceneKernel）"]
        BOOT["SWEngineBootstrap<br/>event_bus + dispatcher + registry"]
        SM["SWSystemManager<br/>tick / frame 驱动"]
        PARTS["SWSceneParts<br/>进程级单例 · 内核定位"]
    end

    subgraph BUS["通信中枢"]
        EB[("SWEventBus<br/>发布/订阅")]
        CD[("SWCommandDispatcher<br/>命令路由/撤销/队列")]
    end

    subgraph MODULES["业务模块（SWModule 子类）"]
        M_TICK["SWRobotTickModule<br/>entity.robot_tick"]
        M_HOLD["SWHoldModule<br/>layer.hold"]
        M_BUILD["SWBuildModule<br/>layer.build"]
        M_HUD["SWHudModule<br/>layer.hud"]
        M_ENT["SWEntityModule<br/>layer.entity"]
    end

    subgraph VIEWS["视图层 view/"]
        V_HOLD["SWHoldLayer<br/>+ SWHoldLayerSystem"]
        V_BUILD["SWBuildLayer<br/>+ SWBuildLayerSystem"]
        V_HUD["SWHudLayer<br/>+ SWHudLayerSystem"]
        V_ENT["SWEntityLayer<br/>+ SWEntityLayerSystem"]
        V_MAP["SWMapLayer"]
    end

    subgraph DOMAIN["领域层 circuit/ entity/ build/ hold/ hud/"]
        D_CIRC["circuit/<br/>求值 · 编译 · 快进"]
        D_BUILD["build/<br/>元件 · 组件 · 定义"]
        D_ENT["entity/<br/>机器人 · 主控 · LED · 节拍器"]
    end

    subgraph RENDER["渲染层 render/"]
        R_ATLAS["atlas"]
        R_DRAW["draw"]
        R_TEX["texture"]
    end

    subgraph DATA["数据层 data/"]
        SESS["sw_session<br/>跨场景状态"]
        SAVE["sw_save_manager"]
        CONST["sw_define<br/>常量/枚举"]
    end

    LM["SWLayerManager<br/>装配层"]

    RS --> K
    LS --> K
    K --> BOOT
    K --> SM
    K --> PARTS
    K -.->|"tick_commands()"| CD
    BOOT --> EB
    BOOT --> CD
    LM -->|"register_modules_to()"| K

    K -->|"start()/stop()"| M_TICK
    K -->|"start()/stop()"| M_HOLD
    K -->|"start()/stop()"| M_BUILD
    K -->|"start()/stop()"| M_HUD
    K -->|"start()/stop()"| M_ENT

    M_TICK <-->|"命令/事件"| EB
    M_HOLD <-->|"命令/事件"| EB
    M_BUILD <-->|"命令/事件"| EB
    M_HUD <-->|"命令/事件"| EB
    M_ENT <-->|"命令/事件"| EB
    M_TICK --> CD
    M_HOLD --> CD
    M_BUILD --> CD
    M_HUD --> CD
    M_ENT --> CD

    M_HOLD -.->|"attach_system"| V_HOLD
    M_BUILD -.->|"attach_system"| V_BUILD
    M_HUD -.->|"attach_system"| V_HUD
    M_ENT -.->|"attach_system"| V_ENT

    V_HOLD -->|"信号→事件"| EB
    V_BUILD -->|"信号→事件"| EB
    V_HUD -->|"信号→事件"| EB
    V_ENT -->|"信号→事件"| EB
    V_MAP --> SM

    V_BUILD --> D_BUILD
    V_ENT --> D_ENT
    D_BUILD --> D_CIRC
    D_ENT --> D_CIRC

    V_MAP --> R_DRAW
    V_BUILD --> R_DRAW
    V_ENT --> R_DRAW
    R_DRAW --> R_ATLAS
    R_DRAW --> R_TEX

    RS --> SESS
    LS --> SESS
    SS --> SESS
    M_ENT --> SAVE
    D_BUILD --> CONST

    style EB fill:#cde,stroke:#369,stroke-width:3px
    style CD fill:#ffe,stroke:#aa3,stroke-width:3px
    style K fill:#dfd,stroke:#393,stroke-width:2px
```

## 4. 模块依赖图

只画"编译期/装配期"依赖（运行期通信走总线，不在此图内，避免连成一片）。

```mermaid
flowchart LR
    subgraph L0["core/runtime"]
        KERNEL_S["sw_scene_kernel.gd"]
        BOOT_S["sw_engine_bootstrap.gd"]
        PARTS_S["sw_scene_parts.gd"]
    end
    subgraph L1["core 基础"]
        EV["core/event_bus/*"]
        CMD["core/command/*"]
        MOD["core/lifecycle/*"]
        REG["core/registry/*"]
        CT["core/contract/*"]
        SYS["core/system/*"]
        MGR["core/manager/sw_layer_manager.gd"]
    end
    subgraph L2["领域与视图"]
        TRT["entity/tick/modules/sw_robot_tick_module.gd"]
        HLD["hold/modules/sw_hold_module.gd"]
        BLD["build/modules/sw_build_module.gd"]
        HUD["hud/modules/sw_hud_module.gd"]
        ENT["entity/entity_modules/sw_entity_module.gd"]
    end
    subgraph L3["装配与场景"]
        ROB["scene/robot/sw_robot_scene.gd"]
        LOG["scene/logic/sw_logic_scene.gd"]
    end

    KERNEL_S --> BOOT_S
    KERNEL_S --> SYS
    KERNEL_S --> PARTS_S
    BOOT_S --> EV
    BOOT_S --> CMD
    BOOT_S --> REG
    REG --> MOD

    MOD --> EV
    MOD --> CMD
    MOD --> CT
    CMD --> EV
    CMD --> CT

    TRT --> MOD
    HLD --> MOD
    BLD --> MOD
    HUD --> MOD
    ENT --> MOD

    HLD --> EV
    BLD --> EV
    HUD --> EV
    ENT --> EV

    MGR --> HLD
    MGR --> BLD
    MGR --> HUD
    MGR --> ENT

    ROB --> KERNEL_S
    ROB --> MGR
    LOG --> KERNEL_S
    LOG --> MGR

    style KERNEL_S fill:#dfd,stroke:#393
    style MOD fill:#cde,stroke:#369
    style MGR fill:#ffd,stroke:#aa3
```

**关键约束**：五个模块都只依赖 `core/lifecycle/sw_module.gd` 与 `core/event_bus/*`、`core/command/*`；
**没有任何一条箭头连接两个模块**。

## 5. 命令系统整体流程

```mermaid
sequenceDiagram
    autonumber
    participant U as 玩家输入
    participant V as 图层（Hold/Build/HUD/Entity）
    participant M as 模块（SWModule）
    participant B as SWEventBus
    participant D as SWCommandDispatcher
    participant T as 目标模块处理器

    U->>V: 鼠标/键盘
    V->>V: handle_input(event)（业务系统）
    V->>M: 信号（经 SWSignalBridge 适配）
    M->>B: publish_event(TOPIC, payload)
    B-->>M: 其它模块收到（订阅者）
    Note over B,M: 事件是"告知"，不返回值

    U->>V: 点工具栏 / 快捷键
    V->>M: 信号
    M->>B: publish_event(HUD_TOOL_SELECTED)
    B-->>D: （场景根订阅后）构造命令对象
    D->>D: dispatch(cmd) → 合并 command.payload() + 形参
    D->>D: _handlers 查表 / validate(ctx)
    D->>T: handler.call(ctx, command)
    T-->>D: bool ok
    D->>B: emit COMMAND_COMPLETED / FAILED / REJECTED
    D-->>V: 命令结果（bool）
```

**两条通道的分工**

| 通道 | 语义 | 是否有返回值 | 典型用途 |
| --- | --- | --- | --- |
| 事件总线 | "事情发生了"——广播通知，0..N 个订阅者 | 否 | 落子请求、选中变化、节拍相位、存档完成 |
| 命令系统 | "请你做这件事"——点对点指令，1 个处理器 | 是（成功/失败） | 选工具、旋转、删除选中、绑定电路、设闸门 |

同一笔操作两边都会发，但**名字分两组**：请求用 `*_REQUESTED` / `BUILD_PLACE`，完成用 `*_CHANGED` / `BUILT`。
这样"模块不会订阅到自己发出的请求"，结构上排除循环。

## 6. 模块启停时序（整体）

```mermaid
sequenceDiagram
    autonumber
    participant SC as 场景根
    participant LM as SWLayerManager
    participant K as SWSceneKernel
    participant R as SWModuleRegistry
    participant M as 各模块
    participant B as SWEventBus
    participant D as SWCommandDispatcher

    SC->>SC: _init()（单例 / 系统对象）
    SC->>LM: 子节点 _ready()（建各图层与系统）
    SC->>SC: 自己的 _ready()
    SC->>SC: system_manager.start()
    SC->>K: _boot_engine_kernel()
    K->>K: setup() → 建 bootstrap（B + D + R）
    SC->>K: kernel.system_manager = system_manager
    SC->>LM: register_modules_to(kernel)
    LM-->>K: register_module(M_TICK/HOLD/BUILD/HUD/ENT)
    SC->>K: start()
    K->>R: 按依赖序启动
    R->>M: start()（幂等）
    M->>D: register_command(id, handler) ×N
    M->>B: listen(topic) ×N
    M-->>K: RUNNING

    Note over SC,K: 运行期：kernel._process → dispatcher.drain()

    SC->>SC: _exit_tree()
    SC->>B: unsub(_bind_handles / _gate_handles)
    SC->>K: engine_kernel.system_manager = null
    SC->>K: stop()
    K->>R: 逆序 stop
    R->>M: stop()
    M->>D: unregister_all(module_id)
    M->>B: unsub_all(module_id)
    M-->>K: STOPPED
    K->>B: clear()
    K->>D: clear()
```

**单模块独立启停**（不影响其它模块）

```mermaid
flowchart LR
    A["kernel.set_module_running(BUILD_LAYER, false)"]
    A --> B{"有模块依赖它？"}
    B -->|"否"| C["只停自己：退订 + 注销命令"]
    B -->|"是"| D["**不级联停**依赖方<br/>依赖方收到事件后自行判断<br/>（模块可以空转，命令返回 false）"]
    C --> E["其余模块继续运行"]
    D --> E
    style D fill:#ffd,stroke:#aa3
```

## 7. 目录结构清单

```
无限地图/
├── core/                       内核（与业务无关，可整体复用）
│   ├── event_bus/              事件总线 + 事件名 + 载荷助手 + 信号桥
│   │   ├── sw_event_bus.gd            发布/订阅中枢
│   │   ├── sw_event_names.gd           全部事件名常量（分组，含载荷注释）
│   │   ├── sw_payload.gd               载荷取值助手（全 static）
│   │   ├── sw_signal_bridge.gd         Godot 信号 → Callable 适配（解决 bind 错位）
│   │   ├── sw_hold_signal_forward.gd   手持层 11 个需转发信号名
│   │   ├── sw_build_signal_forward.gd  建筑层 2 个
│   │   ├── sw_hud_signal_forward.gd    HUD 层 5 个
│   │   └── sw_entity_signal_forward.gd 实体层 4 个
│   ├── command/                命令系统
│   │   ├── sw_command.gd               抽象命令基类
│   │   ├── sw_command_base.gd          通用命令实现
│   │   ├── sw_command_dispatcher.gd    分发器（路由/校验/执行/撤销/队列）
│   │   └── sw_command_ids.gd           全部命令 ID（永不改名、永不复用）
│   ├── lifecycle/              模块生命周期
│   │   ├── sw_module.gd                基类：状态机 + 启停 + 命令/订阅账本
│   │   ├── sw_module_ids.gd            模块 ID
│   │   └── sw_module_state.gd          状态枚举 + 中文标签 + 判定助手
│   ├── contract/               接口契约（面向接口设计）
│   │   ├── sw_i_module.gd
│   │   ├── sw_i_event_bus.gd
│   │   ├── sw_i_command_handler.gd
│   │   └── sw_i_input_handler.gd
│   ├── registry/               模块工厂与注册表
│   │   ├── sw_module_registry.gd
│   │   └── sw_module_factories.gd
│   ├── runtime/                场景装配
│   │   ├── sw_scene_kernel.gd          场景内核（节点），每帧排空命令队列
│   │   ├── sw_engine_bootstrap.gd      引擎装配根（bus + dispatcher + registry）
│   │   └── sw_scene_parts.gd           进程级单例 + 内核定位
│   ├── manager/
│   │   └── sw_layer_manager.gd         装配层：建四图层四系统五模块
│   ├── system/                 帧驱动框架
│   │   ├── sw_system.gd
│   │   ├── sw_system_manager.gd        start() / tick() / frame()
│   │   ├── sw_layer_system.gd          图层业务系统基类
│   │   ├── sw_camera_system.gd
│   │   └── sw_render_system.gd
│   ├── resource/sw_object_pool.gd
│   └── util/{sw_common.gd, sw_static_function.gd}
│
├── circuit/                    电路领域（不含 UI，不含输入处理）
│   ├── compile/                门级编译与优化
│   ├── eval/                   CPU 求值
│   ├── expr/                   表达式构建与描述
│   ├── io/                     IO 方向与名字目录
│   ├── net/                    网表与导出
│   ├── sim/                    仿真（含 fast_forward、bit_batch）
│   │   └── tc/                 时序内核（门/DFF/时钟/事件堆）
│   ├── sw_circuit_clipboard.gd
│   ├── sw_circuit_control.gd
│   └── sw_circuit_manager.gd
│
├── entity/                     实体领域（机器人 / 主控 / LED / 箱子 / 节拍器）
│   ├── entity_modules/sw_entity_module.gd            实体层模块（SWModule）
│   ├── tick/sw_robot_tick.gd                         节拍器 Node 外观（Facade）
│   ├── tick/modules/sw_robot_tick_module.gd          节拍器模块（全部时钟算法）
│   ├── anim/sw_anim_batch.gd
│   ├── sw_entity_layer.gd / sw_entity_layer_system.gd
│   ├── sw_robot_entity.gd / sw_robot_actions.gd / sw_robot_clipboard.gd
│   └── sw_entity_visual.gd
│
├── build/                      建筑领域
│   ├── define/                 定义（sw_build_define / tool_ids / tool_catalog）
│   ├── component/              元件组件（wire/not/led/register/tunnel…）
│   ├── modules/sw_build_module.gd                    建筑层模块（SWModule）
│   └── sw_build_*.gd           各元件实现 + sw_build_manager.gd
│
├── hold/                       手持层领域
│   └── modules/sw_hold_module.gd                     手持层模块（SWModule）
│                                      图层实现见 view/hold/
│
├── hud/                        HUD 层领域
│   └── modules/sw_hud_module.gd                      HUD 层模块（SWModule）
│                                      图层实现见 view/hud/
│
├── view/                       视图（画 + 收输入）
│   ├── base/sw_layer.gd               图层基类（_enter_tree 置托管标记）
│   ├── map/                           地图图层
│   ├── hold/{sw_hold_layer.gd, sw_hold_layer_system.gd, sw_wire_drag_plan.gd}
│   ├── build/{sw_build_layer.gd, sw_build_layer_system.gd}
│   ├── hud/{sw_hud_layer.gd, sw_hud_layer_system.gd, sw_robot_hud_layer.gd, sw_timing_scope.gd}
│   └── camera/sw_camera_2d.gd
│   （四个图层各自把系统信号经 SWSignalBridge 翻译成事件；模块本体在各自领域目录的 modules/ 下）
│
├── render/                     渲染
│   ├── atlas/{sw_atlas.gd, sw_atlas_lod.gd}
│   ├── draw/{sw_draw_manager.gd, sw_draw_data.gd, sw_draw_chunk_data.gd, sw_multi_mesh_instance_2d.gd}
│   └── texture/{sw_signal_texture*.gd, sw_style_texture.gd, sw_signal_eval_gpu.gd}
│
├── scene/                      场景（装配根）
│   ├── robot/{sw_robot_scene.gd, sw_robot_scene.tscn}
│   ├── logic/{sw_logic_scene.gd, sw_logic_scene.tscn}
│   └── split/sw_split_scene.gd
│
├── ui/dialog/{sw_save_dialog.gd, sw_load_dialog.gd}
│
├── data/
│   ├── constants/sw_define.gd   （autoload：SWDefine）
│   ├── save/sw_save_manager.gd
│   └── session/sw_session.gd
│
├── tools/
│   ├── util/sw_self_check_core.gd   （内核自检：54 项）
│   ├── util/sw_time_tool.gd         （autoload）
│   ├── crash/sw_crash_logger.gd     （autoload）
│   ├── perf/sw_performance_monitor.gd
│   └── diagnostics/*.gd
│
├── res/                        资源（.tres 定义 + 图片）
├── test/                       GUT 测试（test/circuit 为主）
├── docs/
│   ├── architecture/refactor-plan.md   改造清单与状态
│   ├── architecture/overview.md        本文
│   └── modules/*.md                    逐模块文档
├── addons/gut/                 GUT 测试框架
└── project.godot
```

**autoload 顺序**（`project.godot`）：`SWDefine` → `SWObjectPoolNode` → `SWCrashLogger` → `SWCommon` → `SWAtlas` → `Ezcha` → `SWTimeTool` → `SWStaticFunction`。

> 注意 `SWObjectPoolNode` 与 `core/resource/sw_object_pool.gd` 的 `class_name SWObjectPool` **刻意不同名**：
> Godot 不允许 autoload 名与全局类名相同（会报 `Class "X" hides an autoload singleton`），
> 而代码里 12 处 `SWObjectPool.InitSWChunkDataObject()` 走的是类名静态调用，所以 autoload 侧让步改名。
内核层脚本**不依赖**任何 autoload（只有视图/领域层与场景根用 `SWDefine`、`SWCommon`）。

## 8. 命名规范

| 类别 | 规则 | 例子 |
| --- | --- | --- |
| 文件名 | `sw_<领域>_<职责>.snake_case` | `sw_robot_tick_module.gd` |
| 类名 | `SW` + 大驼峰 | `SWRobotTickModule` |
| 模块 ID | `&"<域>.<名字>"` | `&"layer.build"` |
| 事件名 | `&"<域>.<动作>"`，域内成组 | `&"build.place"`、`&"entity.beat.phase"` |
| 命令 ID | `&"<域>.<动词>"`，域内成组 | `&"hold.set_tool"` |
| 私有成员 | `_` 前缀 | `_hold_builds`、`_publish_signal` |
| 常量 | `SCREAMING_SNAKE` | `MAX_BEATS_PER_FRAME` |
| 测试 | `test_<行为描述>` | `test_hold_idle_builds_spawns_robot` |

## 9. 扩展指引：新增一个模块

```gdscript
# 1) 新建 <area>/modules/sw_xxx_module.gd
extends SWModule

func module_id() -> StringName:
	return SWModuleIds.XXX            # 先在 sw_module_ids.gd 里加常量

func module_name() -> String:
	return "某某层"

func _on_start() -> bool:
	_install_bridges()                # 系统信号 → 事件
	_register_commands()              # 注册命令处理器
	return true

func _on_stop() -> void:
	_remove_bridges()                 # 只退订/拆桥，不清业务数据
```

```gdscript
# 2) 在 core/manager/sw_layer_manager.gd 里
const XXX_MODULE := preload("res://<area>/modules/sw_xxx_module.gd")
var xxx_module: SWXxxModule = null
# _build_modules() 里建实例 + attach_system
# register_modules_to() 里 kernel.register_module(xxx_module)
```

```gdscript
# 3) 契约层三件套
#    - core/event_bus/sw_event_names.gd        加事件名（含载荷注释）
#    - core/command/sw_command_ids.gd          加命令 ID（永不改名、永不复用）
#    - core/event_bus/sw_xxx_signal_forward.gd 加需转发的信号名清单
```

```gdscript
# 4) 文档：docs/modules/xxx-layer.md（职责/依赖/接口/启停时序/注意事项/Mermaid）
```

**不要做的事**：不要 import 另一个模块；不要在热路径（每拍、每帧）上走命令；
不要在 `_on_stop()` 里清业务数据；不要给 `payload.get("source")` 加"是不是自己"的守卫
（见 [entity-layer.md](../modules/entity-layer.md) 的教训）。

## 10. 已知边界

| 项 | 现状 | 说明 |
| --- | --- | --- |
| 地图图层 | 未模块化 | 只有 `SWMapLayer` + `SWMapLayerSystem`，无跨模块交互，暂不需要 |
| 相机 / 渲染系统 | 未模块化 | 由 `SWSystemManager` 帧驱动，无命令入口 |
| 电路求值 | 未模块化 | 全部由建筑层与实体层在内部调用，无跨模块事件 |
| 测试存档 | 必须设 `DSH_TEST_SAVE_DIR` | 否则 `load_state()` 读玩家真实存档，计数类断言全红 |
