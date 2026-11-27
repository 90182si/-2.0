# 模块：事件总线（EventBus）

## 1. 职责

进程内的**发布/订阅中枢**。所有跨模块的"通知类"通信都走它：
- 维护 `topic -> [订阅]` 表；
- 发布时对订阅者快照遍历（订阅者可以在回调里退订/再订阅，不会越界）；
- 用句柄（int）退订，支持按 owner 批量退订；
- 自动清理"目标对象已释放但忘了退订"的僵尸订阅；
- 提供 `describe()` 供调试面板观察订阅量。

## 2. 依赖

**零依赖**。它不认识任何模块、任何业务概念。
（事件名与载荷由 `core/event_bus/sw_event_names.gd` 定义，但那是契约层，不是总线的依赖。）

## 3. 文件分布

| 文件 | 角色 |
| --- | --- |
| `core/event_bus/sw_event_bus.gd` | 总线本体（`SWEventBus extends RefCounted`） |
| `core/event_bus/sw_event_names.gd` | 全部事件名常量（分组 + 载荷注释） |
| `core/event_bus/sw_payload.gd` | 载荷取值助手（静态，全项目共用） |
| `core/event_bus/sw_signal_bridge.gd` | Godot 信号 → Callable 适配器（解决 `bind` 参数错位） |
| `core/event_bus/sw_hold_signal_forward.gd` 等 4 个 | 各图层"需要转发的信号名"清单 |
| `core/contract/sw_i_event_bus.gd` | 接口契约 |

## 4. 对外接口清单

| 方法 | 说明 |
| --- | --- |
| `on(topic, callable, owner := &"", filter := Callable()) -> int` | 订阅，返回句柄；同一 `(topic, callable, owner)` 重复订阅会被合并并告警 |
| `unsub(handle) -> bool` | 按句柄退订 |
| `unsub_all(owner) -> int` | 按 owner 批量退订（模块停止时用） |
| `unsub_callable(topic, callable) -> bool` | 按 (topic, callable) 精确退订 |
| `emit(topic, payload := {}) -> int` | 发布，返回实际被调用的订阅者数 |
| `count_listeners(topic) -> int` | 有效订阅数（调试用） |
| `clear() -> void` | 清空全部（整体关闭 / 测试收尾） |
| `describe() -> Dictionary` | 订阅表快照 |

## 5. 关键设计决定

### 5.1 `emit` 统一传 1 个实参
```gdscript
s.callable.callv([payload])
```
**所有订阅回调必须至少声明 1 个形参**。这是全项目最容易踩的坑：无参函数订阅会因
"实参过多"失败，而 GDScript 对 Callable 调用失败**不会中断其他逻辑**——症状是
"订阅明明挂上了，但回调从没执行过"，日志里一片安静。

### 5.2 发布前对订阅表做快照
```gdscript
var snapshot := list.duplicate()
```
订阅者可能在回调里 `unsub` 自己或再订阅别人。直接遍历原数组会越界或漏发。

### 5.3 僵尸订阅自动清理
若 `callable.is_valid()` 为 false（目标对象已释放），自动移除该订阅并提示。
这样"节点被 free 但忘了退订"不会变成每帧一次的报错刷屏。

### 5.4 owner 批量退订
模块用 `module_id()` 作为 owner 订阅。模块停止时 `unsub_all(owner)` 一次清干净，
不用逐个记账句柄——但 `SWModule` 仍然逐个记账，因为"精确退订"能避免误伤同名 owner。

## 6. 注意事项

1. **不要在回调里同步发同一条事件**（会造成无限递归）。需要级联时用 `call_deferred` 或命令队列。
2. **`emit` 的返回值是"被调用数"不是"成功数"**：订阅者内部抛错不影响计数。
3. **载荷字典约定"只增不改语义"**：加字段可以，改既有字段的类型/含义会让老订阅者静默错解。
   每个事件的载荷在 `sw_event_names.gd` 里都有注释。
4. **`SWPayload` 的 `get_array`/`get_dictionary` 只有 2 个参数**（没有默认值），
   写 3 个会报 `Parse Error: Too many arguments for "get_array()" call`。

## 7. Mermaid 生命周期流程图

```mermaid
flowchart TD
    CREATE["创建（SWEngineBootstrap._ready）"]
    EMPTY["空表<br/>_subs = {}"]
    LISTEN["on(topic, callable, owner, filter)"]
    DEDUP{"同 (topic, callable, owner)<br/>已存在？"}
    REG["_subs[topic].append(Subscription{handle, callable, filter, owner, dead})"]
    EMIT["emit(topic, payload)"]
    HAS{"topic 有订阅？"}
    SNAP["快照：list.duplicate()"]
    LOOP["逐个订阅："]

    CHK_DEAD{"sub.dead？"}
    CHK_VALID{"callable.is_valid()？"}
    ZOMBIE["_zombie_cleanup()<br/>（目标对象已释放，移除）"]
    CHK_FILTER{"有 filter？"}
    CALLF["filter.call(payload)<br/>false 则跳过"]
    CALL["callable.callv([payload])<br/>★ 固定 1 个实参"]
    UNSUB["unsub(handle)<br/>→ dead=true + 延迟清理（_emitting 期间）"]
    UNSUB_OWNER["unsub_all(owner)<br/>（模块停止时）"]
    CLEAR["clear()<br/>（整体关闭 / 测试收尾）"]
    FLUSH["_flush_pending_unsub()"]
    RETURN["返回 called 计数"]

    CREATE --> EMPTY
    EMPTY --> LISTEN
    LISTEN --> DEDUP
    DEDUP -->|"是：合并 + 告警"| EMPTY
    DEDUP -->|"否"| REG
    REG --> EMPTY
    EMIT --> HAS
    HAS -->|"否"| RETURN
    HAS -->|"是"| SNAP
    SNAP --> LOOP
    LOOP --> CHK_DEAD
    CHK_DEAD -->|"是"| LOOP
    CHK_DEAD -->|"否"| CHK_VALID
    CHK_VALID -->|"否"| ZOMBIE
    ZOMBIE --> LOOP
    CHK_VALID -->|"是"| CHK_FILTER
    CHK_FILTER -->|"有"| CALLF
    CALLF --> LOOP
    CHK_FILTER -->|"无"| CALL
    CALL --> LOOP
    LOOP -->|"遍历完"| FLUSH
    FLUSH --> RETURN
    UNSUB --> FLUSH
    UNSUB_OWNER --> FLUSH
    CLEAR --> EMPTY

    style CALL fill:#fdd,stroke:#a33
    style EMIT fill:#cde,stroke:#369
    style ZOMBIE fill:#ffd,stroke:#aa3
```