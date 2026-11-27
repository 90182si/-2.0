# 模块：手持层（Hold Layer）

## 1. 职责

手持层管"玩家手上拿着什么"，以及"拿着东西时的鼠标交互"：
- 维护**手持内容**（`_hold_builds`：要放的元件/实体列表）与阴影预览；
- 处理鼠标左/右键：放置、擦除、Ctrl 框选、Ctrl 复制/替换；
- 处理电线拖拽（直线 / 桥 / 隧道 / 拐角），把拖拽结果解析成一批放置请求；
- 处理旋转（`Rotation` 动作）、ESC 取消、清空；
- 把"要放什么、放在哪"翻译成**事件**抛给总线，自己**不碰**建筑表与实体表。

## 2. 依赖

| 依赖 | 方向 | 说明 |
| --- | --- | --- |
| `core/lifecycle/sw_module.gd` | 继承 | `SWHoldModule extends SWModule` |
| `core/event_bus/sw_signal_bridge.gd` | 工具 | 把 Godot 信号转成"键已固化"的 Callable |
| `core/event_bus/sw_hold_signal_forward.gd` | 契约 | 11 个待转发信号名清单 |
| `build/define/sw_build_tool_catalog.gd` | 调用 | 工具 ID ↔ 元件定义互译 |
| `view/base/sw_layer.gd` | 宿主 | 图层基类，`_enter_tree` 打 `SWLayer` 组标记 |
| `core/manager/sw_layer_manager.gd` | 被装配 | 创建系统、建模块、注入、注册进内核 |
| `SWEventBus` / `SWCommandDispatcher` | 通信 | 只通过这两者对外 |

**不依赖**：建筑层、实体层、HUD 层。它对世界的说法只有"要在这里放这个"。

## 3. 文件分布

| 文件 | 角色 |
| --- | --- |
| `hold/modules/sw_hold_module.gd` | 引擎模块（`SWHoldModule extends SWModule`），命令 + 信号→事件翻译 |
| `view/hold/sw_hold_layer_system.gd` | 业务系统（639 行，鼠标/电线/旋转/手持数据） |
| `view/hold/sw_hold_layer.gd` | 图层节点（托管钩子：把系统信号转成事件） |
| `view/hold/sw_wire_drag_plan.gd` | 电线拖拽路径规划（纯算法） |
| `view/hold/sw_wire_bridge_plan.gd` | 电线桥梁规划（纯算法） |
| `core/event_bus/sw_hold_signal_forward.gd` | 11 个信号名清单 |

## 4. 对外接口清单

### 4.1 模块 `SWHoldModule`

| 成员 | 说明 |
| --- | --- |
| `attach_system(system) -> bool` | 注入手持层系统（装配层调用） |
| `get_layer_system()` | 取系统（**仅供装配/调试**，业务方请走命令） |
| `ensure_bridges() -> void` | 非托管模式下补装信号桥（幂等） |
| `is_hold_empty() -> bool` | 是否空手 |
| `is_place_drag_active() -> bool` | 是否正在拖放 |
| `get_hold_builds() -> Array` | 手持内容快照（复制，不暴露内部引用） |
| `set_rect_select_enabled(value)` | 开关"空手时起框选" |

### 4.2 命令（9 条）

| 命令 ID | args | 语义 |
| --- | --- | --- |
| `HOLD_SET_TOOL` | `{tool: StringName}` 或 `{build_define}`（空=清空） | 选择工具，走 `SWBuildToolCatalog.resolve_tool()` 翻译 |
| `HOLD_ROTATE` | `{clockwise: bool = true, times: int = 1}` | 旋转手持（逆时针 = `times * 3`） |
| `HOLD_CLEAR` | — | 清空手持（等价 `set_hold_tool(null)`） |
| `HOLD_SET_TUNNEL_MODE` | `{enabled: bool}` | 电线隧道模式，发 `HOLD_TOOL_CHANGED{tunnel_mode}` |
| `HOLD_SET_RECT_SELECT` | `{enabled: bool}` | 同上，控制空手框选 |
| `HOLD_SET_BUILDS` | `{builds: Array, center: Vector2i}` | 直接置手持内容（粘贴/复制准备后） |
| `HOLD_INSTALL_PREPARED` | `{draw_data, shadow_data, make_visible}` | 安装分帧准备好的手持 |
| `HOLD_COMMIT` | `{cell: Vector2i}` | 把当前手持在指定格落下（发 `hold_idle_builds`） |

### 4.3 发出的事件（完成通知 / 请求）

| 事件 | 载荷 | 触发 |
| --- | --- | --- |
| `BUILD_PLACE` | `{builds, positions, replace, source}` | 手持落子（建筑层消费） |
| `BUILD_REMOVE` | `{positions, source}` | 右键擦除（建筑层消费） |
| `ENTITY_PLACE_REQUESTED` | `{builds, positions, replace, source}` | **同一笔落子**（实体层消费） |
| `ENTITY_REMOVE_REQUESTED` | `{positions, source}` | 同一笔擦除（实体层消费） |
| `BUILD_SELECT_RECT` / `BUILD_DESELECT_RECT` | `{rect}` | Ctrl 框选 / 取消框选 |
| `HOLD_CLEARED` / `ENTITY_HOLD_CLEARED` | `{}` | 手持被清空 |
| `HOLD_TOOL_CHANGED` | `{empty}` / `{tunnel_mode}` | 手持内容变了 / 隧道模式变了 |
| `HOLD_HOVER_CHANGED` | `{build}` | 鼠标悬浮元件变化 |
| `HOLD_DRAG_STARTED` / `HOLD_DRAG_ENDED` / `HOLD_PLACE_ENDED` / `HOLD_ERASE_ENDED` | `{kind}` / `{}` | 拖拽与收尾 |

> **为什么一笔落子发两条事件**：`BUILD_PLACE` 与 `ENTITY_PLACE_REQUESTED` 的消费方
> 语义不同（建筑 vs 实体）。合成一条就得让建筑层认识实体层，或被订阅者各自猜载荷。

### 4.4 订阅的事件

手持层**不订阅任何事件**——它是纯生产者。这样它永远不可能与自己形成循环。

## 5. 启停时序

```
未初始化 → start()
             ├─ _install_bridges()：托管模式由图层转发，否则自己连系统信号
             ├─ _register_commands()：9 条 HOLD_* 命令
             └─ RUNNING
         运行中
             ├─ 鼠标 → 系统 → 信号 → 桥 → _publish_signal → 总线
             └─ 命令 → 处理器 → 系统公开方法
         → stop()
             ├─ 拆桥（断开系统信号）
             ├─ clear_hold_for_prepare()（把手持收起，避免画面里悬着一个死工具）
             └─ 基类 _rollback() 注销命令与事件订阅
```

**"托管模式"是什么**：图层 `_enter_tree` 时若自身声明了 `managed_by_layer_manager` 字段，
`SWLayer` 基类会把它置 true。此后由**图层**负责把系统信号转成事件，模块自己不再连信号；
否则两边都转就会**双重投递**（放一个机器人出来两个）。

## 6. 注意事项（踩过的坑）

1. **`Callable.bind()` 的参数永远追加在实参之后**。
   曾写成 `connect(sig, Callable(self, "_forward").bind(signal_name))` 配
   `func _forward(a = null, b = null, c = null, signal_name = &"")`。0 参数信号碰巧能用，
   **1 参数信号（`hover_build_changed(build)`）键会落到第 2 位**，`signal_name` 恒为空，
   `match` 全落 `default` —— 事件一个都不发，**且完全不报错**。
   解法：统一用 `SWSignalBridge.make(source, signal_name, sink)`，键由闭包捕获。
2. **托管标记必须查图层，不能查系统**。`SWLayerSystem` 上没有
   `managed_by_layer_manager` 字段，查它恒得 null → 模块误判为"未托管" → 重复投递。
   正确写法：`var view_node: Variant = layer_system.get("view")` 判 `is Node` 再 `get(...)`。
3. **`has_method()` 不认属性**。`sw_layer.gd` 里探测托管标记曾用
   `has_method("managed_by_layer_manager")`，属性不算法，恒 false，标记永远不置位，
   四个图层全部静默不转发。正确写法：`if "managed_by_layer_manager" in self:`。
4. **`hold_cleared` 不等于"手持变了"**。换工具时 `hold_cleared` 是**先**发的（那时手持还是
   空的），工具真正装进 `_hold_builds` 之后没有任何通知。为此新增 `hold_state_changed`
   信号（在 `install_prepared_hold()` 末尾发，是全流程唯一汇聚点），供只关心"当前是否为空"
   的消费者（如框选闸门）使用。
5. **`bool(obj.get("x"))` 是运行时错误**（`Nonexistent 'bool' constructor`），
   而且会把同进程后续测试全带崩。必须 `var f: Variant = obj.get("x")` 再 `f is bool and f == true`。

## 7. Mermaid 生命周期流程图

```mermaid
flowchart TD
    subgraph 装配["SWLayerManager（装配层）"]
        LM_READY["_ready()"]
        LM_BUILD["_build_modules()<br/>new SWHoldModule + attach_system"]
        LM_REG["register_modules_to(kernel)"]
    end

    subgraph 图层["SWHoldLayer（Node 图层）"]
        LAYER_ENTER["_enter_tree()<br/>SWLayer 基类打 SWLayer 组<br/>并置 managed_by_layer_manager = true"]
        LAYER_READY["_ready()"]
        LAYER_HOOK["call_deferred('_install_module_hooks')<br/>（必须延后：子节点 _ready 早于父节点，<br/>此刻 layer_system 还是 null）"]
        LAYER_FWD["_forward_publish(key, a, b, c)"]
        LAYER_UNHOOK["_exit_tree() → _remove_module_hooks()"]
    end

    subgraph 模块["SWHoldModule（SWModule）"]
        U0["UNINITIALIZED"]
        START["_on_start()<br/>_install_bridges + _register_commands"]
        RUN["RUNNING"]
        STOPPING["_on_stop()<br/>拆桥 + 收起手持"]
        STOP["STOPPED"]
    end

    SYS["SWHoldLayerSystem<br/>hold_idle_builds / hold_remove_builds<br/>select_builds_by_rect / hold_cleared<br/>hold_state_changed ...（11 个）"]

    subgraph 总线["SWEventBus"]
        BUS["BUILD_PLACE / BUILD_REMOVE<br/>ENTITY_PLACE_REQUESTED / ENTITY_REMOVE_REQUESTED<br/>HOLD_* / BUILD_SELECT_RECT ..."]
    end

    subgraph 命令["SWCommandDispatcher"]
        CMD["HOLD_SET_TOOL / HOLD_ROTATE / HOLD_CLEAR<br/>HOLD_SET_TUNNEL_MODE / HOLD_SET_RECT_SELECT<br/>HOLD_SET_BUILDS / HOLD_INSTALL_PREPARED / HOLD_COMMIT"]
    end

    CONSUMERS["消费方<br/>SWBuildModule（BUILD_*）<br/>SWEntityModule（ENTITY_*_REQUESTED）<br/>场景根（框选闸门）"]

    LM_READY --> LAYER_ENTER
    LAYER_ENTER --> LAYER_READY
    LM_READY --> LM_BUILD
    LM_BUILD -->|"attach_system"| U0
    LM_BUILD --> LM_REG
    LM_REG -->|"kernel.start()"| START
    U0 --> START
    START -->|"托管模式：不自己连信号"| RUN
    LAYER_READY --> LAYER_HOOK
    LAYER_HOOK -->|"系统信号 → 桥"| LAYER_FWD
    LAYER_FWD -->|"_publish_signal"| RUN
    SYS -->|"emit 信号"| LAYER_HOOK
    RUN -->|"publish_event"| BUS
    BUS --> CONSUMERS
    CMD -->|"dispatch(cmd)"| RUN
    RUN -->|"调用系统公开方法"| SYS
    LAYER_UNHOOK -->|"图层退出树"| STOPPING
    RUN --> STOPPING
    STOPPING --> STOP
    STOP -->|"再次 start()"| START

    style RUN fill:#cde,stroke:#369
    style BUS fill:#fdd,stroke:#a33
    style CMD fill:#ffe,stroke:#aa3
    style LAYER_HOOK fill:#ffd,stroke:#aa3
```