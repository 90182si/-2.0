# 模块：命令系统（Command System）

## 1. 职责

把所有"改变世界状态的操作"统一成**命令对象**，由**分发器**集中调度：
- 命令对象携带 `command_id` / 显示名 / 业务参数 / 可选撤销能力；
- 分发器做路由（谁是处理器）→ 校验（`validate`）→ 执行（`handler`）→ 记账 → 发事件；
- 支持同步 `dispatch()` 与异步 `enqueue()` + 每帧 `drain()`；
- 支持撤销/重做栈（可选，只有声明 `can_undo()` 的命令才入栈）；
- 无人处理时发 `COMMAND_REJECTED`（而不是抛错），UI 可据此把按钮置灰。

**外部代码只能经分发器下发指令，不能直接调用模块内部函数。**

## 2. 依赖

| 依赖 | 方向 | 说明 |
| --- | --- | --- |
| `core/command/sw_command.gd` | 抽象基类 | `command_id / display_name / payload / tag / can_undo / validate / execute` |
| `core/command/sw_command_base.gd` | 通用实现 | 为"转调既有方法"准备的函数式命令对象 |
| `core/command/sw_command_ids.gd` | 契约 | 全部命令 ID（**永不改名、永不复用**） |
| `core/event_bus/sw_event_bus.gd` | 发送 | `COMMAND_*` 事件 |
| `core/event_bus/sw_payload.gd` | 工具 | 处理器从 ctx.args 取值 |
| `core/contract/sw_i_command_handler.gd` | 契约 | 处理器签名接口 |

## 3. 文件分布

| 文件 | 角色 |
| --- | --- |
| `core/command/sw_command.gd` | 抽象命令基类 |
| `core/command/sw_command_base.gd` | 通用命令实现（`SWCommandBase`） |
| `core/command/sw_command_dispatcher.gd` | 分发器（334 行） |
| `core/command/sw_command_ids.gd` | 命令 ID 枚举 |
| `core/contract/sw_i_command_handler.gd` | 处理器契约 |

## 4. 对外接口清单

### 4.1 分发器 `SWCommandDispatcher`

| 方法 | 说明 |
| --- | --- |
| `register(command_id, handler, owner := &"") -> bool` | 注册处理器；同 ID 重复注册返回 false 并告警 |
| `unregister(command_id) -> bool` | 注销单个 |
| `unregister_all(owner) -> int` | 按模块批量注销（模块 stop 时用） |
| `can_dispatch(command_id) -> bool` | 是否有人能处理（UI 置灰用） |
| `dispatch(command, args := {}, record_undo := true) -> bool` | 同步执行 |
| `enqueue(command, args := {}) -> int` | 入队，返回队列长度 |
| `drain(budget_usec := DEFAULT_DRAIN_BUDGET_USEC) -> int` | 排空队列（每帧调一次），返回执行条数 |
| `set_event_bus(bus)` | 注入总线 |
| `undo()` / `redo()` | 撤销 / 重做 |
| `describe()` / 统计 | 调试面板数据 |

### 4.2 处理器签名（固定）

```gdscript
func(ctx: Dictionary, command: SWCommand) -> bool
# ctx = { "event_bus": SWEventBus, "dispatcher": SWCommandDispatcher, "args": Dictionary }
```

- 返回 `true` = 成功；`false` = 失败（分发器发 `COMMAND_FAILED`）。
- `validate(ctx)` 返回**非空字符串**即拒绝（发 `COMMAND_REJECTED`，**不惊动处理器**）。

### 4.3 事件

| 事件 | 载荷 |
| --- | --- |
| `COMMAND_ENQUEUED` | `{command_id, command_name, queue_size}` |
| `COMMAND_DISPATCHED` | `{command_id, command_name, owner}` |
| `COMMAND_COMPLETED` | `{command_id, command_name}` |
| `COMMAND_REJECTED` | `{command_id, command_name, reason}` |
| `COMMAND_FAILED` | `{command_id, command_name, reason}` |
| `COMMAND_UNDONE` | `{command_id, command_name}` |

## 5. 命令系统整体流程

```mermaid
flowchart TD
    CALLER["调用方<br/>（场景根 / HUD / 图层 / 其它模块）"]
    BUILD["构造命令对象<br/>SWCommandBase.new(id, 显示名, args)"]
    WHICH{"需要排队？"}
    Q["enqueue(command, args)"]
    QUEUE[("_queue（FIFO）")]
    TICK["场景内核 _process<br/>→ kernel.tick_commands()"]
    DRAIN["drain(budget_usec)"]
    DISP["dispatch(command, args, record_undo)"]

    MERGE["合并参数<br/>merged = command.payload()<br/>再用形参覆盖"]
    CTX["_make_ctx(merged)<br/>{event_bus, dispatcher, args}"]
    EXEC["_execute(command, ctx, record_undo)"]

    HAS{"_handlers 有该 ID？"}
    REJ1["_stat_rejected++<br/>emit COMMAND_REJECTED<br/>reason='无处理器（模块可能未启动）'"]
    VAL{"validate(ctx) 返回空串？"}
    REJ2["_stat_rejected++<br/>emit COMMAND_REJECTED"]
    EMIT_D["emit COMMAND_DISPATCHED"]
    VALID{"handler.is_valid()？"}
    FAIL1["_handlers.erase(cid)<br/>_stat_failed++<br/>emit COMMAND_FAILED<br/>reason='处理器已失效'"]
    RUN["bool ok = handler.call(ctx, command)"]
    OK{"ok？"}
    SUCC["_stat_executed++<br/>emit COMMAND_COMPLETED<br/>(record_undo 且 can_undo → 入撤销栈)"]
    FAIL2["_stat_failed++<br/>emit COMMAND_FAILED"]

    UNDO["undo()<br/>→ 栈顶 command.undo(ctx)<br/>→ emit COMMAND_UNDONE"]
    REDO["redo()<br/>→ 重新 execute"]

    CALLER --> BUILD
    BUILD --> WHICH
    WHICH -->|"是"| Q
    Q --> QUEUE
    QUEUE --> TICK
    TICK --> DRAIN
    DRAIN --> DISP
    WHICH -->|"否"| DISP
    DISP --> MERGE
    MERGE --> CTX
    CTX --> EXEC
    EXEC --> HAS
    HAS -->|"否"| REJ1
    HAS -->|"是"| VAL
    VAL -->|"否：有拒绝理由"| REJ2
    VAL -->|"是"| EMIT_D
    EMIT_D --> VALID
    VALID -->|"否"| FAIL1
    VALID -->|"是"| RUN
    RUN --> OK
    OK -->|"true"| SUCC
    OK -->|"false"| FAIL2
    SUCC -.->|"允许撤销"| UNDO
    UNDO -.-> REDO

    style EXEC fill:#cde,stroke:#369
    style SUCC fill:#dfd,stroke:#393
    style REJ1 fill:#fdd,stroke:#a33
    style REJ2 fill:#fdd,stroke:#a33
    style FAIL1 fill:#fdd,stroke:#a33
    style FAIL2 fill:#fdd,stroke:#a33
    style MERGE fill:#ffd,stroke:#aa3
```

## 6. 注意事项（踩过的坑）

1. **参数合并是必须的**。`dispatch()` 的第二形参是 `args`，而 `SWCommandBase.new(id, name, args)`
   把参数放在**命令对象**里。分发器曾经只认第二个形参，于是写法 ② 的处理器从 `ctx.args`
   读到空字典 → 所有可选参数落到默认值 → **"命令执行成功了，但没生效"**（框选闸门永远读成
   `true`，手持工具时仍能框选）。现在 `dispatch()` 与 `enqueue()` 都以 `command.payload()`
   为底、形参覆盖。
2. **必须包成命令对象**。`dispatch(SWCommandIds.X, {...})` 会报
   `Parse Error: Invalid argument for "dispatch()" function: argument 1 should be "SWCommand" but is "StringName"`
   ——而 Parse Error 会让整个脚本加载失败，症状是"所有场景用例一起红"，完全不像一个调用写错。
3. **一个命令 ID 只能有一个处理器**。`ENTITY_STEP_BEAT` 因此**故意不注册**（单拍推进归节拍器的
   `ROBOT_STEP_ONCE`）。重复注册会被拒绝并告警。
4. **命令 ID 永不改名、永不复用**。改名会让存档里记录的"待执行命令"失效，复用会让老代码静默
   打到新语义上。
5. **热路径不要走命令**。电路求值、实体逐拍推进每秒几十次，走分发器（字典查表 + 事件发射）
   会掉帧。命令只用于玩家操作这类低频入口。

## 7. Mermaid 生命周期流程图

```mermaid
flowchart TD
    INIT["目录系统启动<br/>SWEngineBootstrap._ready"]
    NEW["SWCommandDispatcher.new()"]
    BIND["set_event_bus(event_bus)"]
    IDLE["空闲<br/>_handlers = {} / _queue = []"]

    subgraph 模块启动["各模块 start()"]
        M1["SWModule._on_start()"]
        M2["register_command(id, handler)<br/>→ dispatcher.register(id, handler, module_id())"]
        M3["记录到 _registered_commands 账本"]
    end

    subgraph 运行["运行期"]
        R1["dispatch() 同步"]
        R2["enqueue() 异步 → drain()"]
        R3["undo() / redo()"]
    end

    subgraph 模块停止["各模块 stop()"]
        S1["_rollback()：逆序撤销"]
        S2["dispatcher.unregister(id)"]
        S3["或 unregister_all(module_id)"]
    end

    SHUTDOWN["整体关闭<br/>clear() / 对象释放"]

    INIT --> NEW
    NEW --> BIND
    BIND --> IDLE
    IDLE --> M1
    M1 --> M2
    M2 --> M3
    M3 -->|"重复注册同 ID"| REJECT["返回 false + 告警<br/>（不覆盖已有处理器）"]
    M3 --> R1
    M3 --> R2
    R1 --> R3
    R2 --> R3
    R3 -->|"模块 stop"| S1
    S1 --> S2
    S1 --> S3
    S2 --> IDLE
    S3 --> IDLE
    IDLE --> SHUTDOWN

    style R1 fill:#cde,stroke:#369
    style R2 fill:#cde,stroke:#369
    style M2 fill:#dfd,stroke:#393
    style REJECT fill:#fdd,stroke:#a33
```