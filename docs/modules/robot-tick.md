# 模块：机器人节拍器（RobotTick）

## 1. 职责

把"时间"变成"节拍"，并把节拍推给实体层。它是整个仿真世界的时钟源：
- 维护累加器与半拍时钟，把每帧 `delta` 换算成"要走几个半拍"；
- 每走一个半拍，交替调用实体层的 `step_beat_high()` / `step_beat_low()`；
- 做过载保护：单帧耗时超预算时自动降频（`slow_scale`），把时间"摊薄"到后续帧；
- 做过载加速：大跳变时走 I/O 快进 / 仿射快进 / 链式快进，避免逐拍空转；
- 统计并暴露实时频率（实际频率 / 虚拟频率），供性能面板显示。

**它不认识任何具体电路、不碰渲染、不碰存档。**

## 2. 依赖

| 依赖 | 方向 | 说明 |
| --- | --- | --- |
| `core/module/sw_module.gd` | 继承 | 生命周期基类（start/stop/状态机/命令注册/事件订阅） |
| `core/event/sw_event_bus.gd` | 发送 | 发 `ENTITY_BEAT_PHASE`、`ENTITY_TICK_STATE_CHANGED` |
| `core/command/sw_command_ids.gd` | 契约 | `ROBOT_*` 6 条命令 ID |
| `core/event/sw_payload.gd` | 工具 | 从 ctx.args 安全取值 |
| 实体层系统（**鸭子类型**，不 import） | 单向调用 | `step_beat_high/low`、`step_beat`、`begin_tick_batch/end_tick_batch`、`try_fast_forward_io`、`try_affine_fast_forward`、`try_chain_fast_forward`、`ff_big_jump_ready`、`get_entity_count`、`beat_period_sec` 属性 |

> **为什么实体层是鸭子类型**：`test/circuit/test_robot_runtime.gd` 会注入假对象
> （`bind_entity_system(_sys)`），钉死类型会让测试无法构造替身，也会让 core 反向依赖 domain。

## 3. 文件分布

| 文件 | 角色 |
| --- | --- |
| `domain/entity/tick/modules/sw_robot_tick_module.gd` | **逻辑核心**，`SWRobotTickModule extends SWModule` |
| `domain/entity/tick/sw_robot_tick.gd` | **Node 外观**，`SWRobotTick extends Node`，把旧公开 API 原样转发给核心 |

**设计理由**：`SWRobotTick` 必须仍是 Node —— 4 个测试 `preload(...).new()` 后直接用，
`scene/split/sw_split_scene.gd` 靠 `has_signal("phase_changed")` 连接，节点名也不能改。
但 Node 不该承载时钟算法，于是拆成"外观 + 核心"：外观保留节点身份与信号，核心是可独立
测试、可脱离场景树运行的纯逻辑对象。

## 4. 对外接口清单

### 4.1 Node 外观 `SWRobotTick`（兼容层，签名与旧版一致）

| 成员 | 说明 |
| --- | --- |
| `signal phase_changed(high: bool)` | 每个半拍触发，**分屏壳与测试依赖它，不可删** |
| `period_sec` / `frame_budget_usec` / `slow_max_scale` | 属性，setter 转发到核心 |
| `enabled` | 开关；置 false 等价于 `pause()`，置 true 等价于按需 `resume()` |
| `entity_system` | 绑定的实体层系统（鸭子类型） |
| `beat_count` / `moved_total` / `slow_scale` / `actual_hz` / `real_hz` | 只读转发 |
| `bind_entity_system(sys)` / `tick_once()` / `tick_high()` / `tick_low()` | 手动驱动 |
| `pause()` / `resume()` / `is_running()` / `step_once()` / `reset_clock()` | 运行控制 |
| `get_phase_frac()` / `get_beat_count()` / `get_actual_hz()` / `get_virtual_hz()` / `get_real_hz()` / `get_slow_scale()` | 查询 |
| `set_period(sec)` / `_adapt_speed(dt_us, n_half = 0)` | 配置 / 测试钩子 |
| `get_tick_module() -> SWRobotTickModule` | 取核心（装配层与文档使用） |
| `manual_advance(delta)` | 不挂树场景下手动推进（测试用） |

### 4.2 核心模块 `SWRobotTickModule`

| 成员 | 说明 |
| --- | --- |
| `advance(delta: float) -> void` | 主驱动，等价于旧 `_physics_process` 全体逻辑 |
| `advance_manual(delta: float) -> void` | 手动推进，**按墙钟实测耗时**（与 advance 同口径） |
| `tick_once()` / `tick_high()` / `tick_low()` / `get_phase_frac()` | 单步驱动与相位查询 |
| `pause()` / `resume()` / `is_running()` / `step_once()` / `reset_clock()` | 运行控制 |
| `bind_entity_system(sys)` / `set_period(sec)` | 配置 |
| `get_effective_period() -> float` | `period_sec * slow_scale` |
| `set_phase_listener(listener: Callable)` | 外观用它把事件转回 Godot 信号 |

### 4.3 命令（6 条）

| 命令 ID | args | 语义 |
| --- | --- | --- |
| `ROBOT_PAUSE` | — | 暂停 |
| `ROBOT_RESUME` | — | 继续 |
| `ROBOT_RESET_CLOCK` | — | 清累加器与相位 |
| `ROBOT_SET_PERIOD` | `{period_sec: float}` | 设半拍基准周期 |
| `ROBOT_STEP_ONCE` | — | 单步一拍（未绑系统时返回 false） |
| `ROBOT_RESET_SPEED` | — | 降频系数归 1 |

### 4.4 事件

| 事件 | 载荷 | 说明 |
| --- | --- | --- |
| `ENTITY_BEAT_PHASE` | `{high, beat, slow_scale, period_sec}` | **只在电平翻转时发**（高频下逐相位广播会灌爆总线）；`phase_changed` 信号仍每相位触发 |
| `ENTITY_TICK_STATE_CHANGED` | `{running, period_sec, effective_period_sec, slow_scale, beat}` | 启动/停止/改周期时发 |

## 5. 启停时序

```
未初始化 → start()
             ├─ 注册 6 条 ROBOT_* 命令
             ├─ enabled 摆回 true（"运行中临时禁用"语义，不是"停机"）
             └─ 状态 → RUNNING，发 MODULE_STARTED
         运行中
             ├─ advance(delta) 每物理帧驱动
             └─ pause()/resume() 只切闸门，不改状态机
         → stop()
             ├─ 注销命令、退订事件
             ├─ 清累加器与频率窗口（**不清 beat_count**：业务数据不该被停模块改动）
             └─ 状态 → STOPPED，发 MODULE_STOPPED
```

**重复启停防护**：由 `SWModule` 基类保证——`start()` 在 RUNNING 状态下直接返回成功；
`stop()` 在未启动状态下直接返回；命令注册与事件订阅成对记账，`_rollback()` 统一逆序撤销。

## 6. 注意事项（踩过的坑）

1. **`advance_manual` 必须按墙钟实测耗时，不能传 0**。
   曾把它写成 `_advance_impl(delta, 0)`（"手动推进不该计耗时"），结果
   `_frame_cost` 恒返回 0 → `_adapt_speed` 的 `dt_us <= 0` 直接早退 → **降频彻底失效**，
   而且 `_us_per_half` 永远停在 0，前馈钳制那一支也永远不生效——等于悄悄废掉了节拍器
   最重要的一道限流闸门。用例 `test_tick_actual_hz_drops_when_limited` 就是这么红的。
2. **`enabled` 与 `_running` 是两件事**。`enabled` 是"运行中临时禁用"的闸门，
   `_running` 是时钟是否在走。`_on_enable_changed(true)` 只在 `entity_system != null` 时
   才 `resume()`（`_sync_auto_gate()`），否则会顺手把 `slow_scale` 归 1。
3. **子类不能重新声明父类已声明的成员**。`SWModule` 里 `enabled` 是带 getter/setter 的属性、
   `start/stop/reset` 是方法，子类都不能再声明一遍；只有属性可覆写。所以"模块禁用=暂停节拍"
   必须写在 `_on_enable_changed` 里，不能覆写 `enabled`。
4. **节点名 `SWRobotTick`、`class_name SWRobotTick extends Node`、`signal phase_changed` 三者都不可动**，
   有多个测试与分屏壳直接依赖。

## 7. Mermaid 生命周期流程图

```mermaid
flowchart TD
    subgraph 装配["装配层（场景根 / SWLayerManager）"]
        BOOT["_boot_engine_kernel()"]
        KERNEL["SWSceneKernel.start()"]
    end

    subgraph 模块["SWRobotTickModule（SWModule）"]
        U0["UNINITIALIZED"]
        START["start()"]
        RUN["RUNNING<br/>advance(delta) 每物理帧"]
        PAUSE["暂停闸门<br/>_running = false"]
        STOPPING["STOPPING"]
        STOP["STOPPED"]
        FAIL["FAILED"]
    end

    subgraph 外观["SWRobotTick（Node 外观）"]
        FACADE["_physics_process(delta)"]
        SIG["signal phase_changed(high)"]
    end

    subgraph 总线["SWEventBus"]
        EV1["ENTITY_BEAT_PHASE"]
        EV2["ENTITY_TICK_STATE_CHANGED"]
    end

    subgraph 命令["SWCommandDispatcher"]
        CMD["ROBOT_PAUSE / RESUME / RESET_CLOCK<br/>ROBOT_SET_PERIOD / STEP_ONCE / RESET_SPEED"]
    end

    ENT["实体层系统（鸭子类型）<br/>step_beat_high / step_beat_low<br/>begin/end_tick_batch<br/>try_fast_forward_io / affine / chain"]

    BOOT --> KERNEL
    KERNEL -->|"register_module"| U0
    U0 -->|"start()"| START
    START -->|"注册 6 条命令"| CMD
    START --> RUN
    START -.->|"失败"| FAIL
    RUN -->|"stop()"| STOPPING
    STOPPING -->|"注销命令 + 退订 + 清累加器<br/>（保留 beat_count）"| STOP
    STOP -->|"再次 start()"| START
    STOPPING -.->|"异常"| FAIL

    RUN <-->|"_running 开关"| PAUSE
    pause_sig["pause() / enabled=false"] --> PAUSE
    resume_sig["resume() / enabled=true<br/>（仅 entity_system != null）"] --> RUN

    FACADE -->|"advance(delta)"| RUN
    RUN -->|"逐半拍交替调用"| ENT
    RUN -->|"电平翻转时发"| EV1
    RUN -->|"启动/停止/改周期时发"| EV2
    EV1 -->|"set_phase_listener 转成信号"| SIG

    CMD -->|"dispatch(cmd)"| RUN

    style RUN fill:#cde,stroke:#369
    style EV1 fill:#fdd,stroke:#a33
    style ENT fill:#dfd,stroke:#393
    style CMD fill:#ffe,stroke:#aa3
```