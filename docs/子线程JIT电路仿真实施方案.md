# 子线程 JIT 电路仿真实施方案

> 回答「电路编译成机器码，子线程一直跑，输出口 LED 的值放共享内存，主线程帧刷新时读取刷色，是否可行」。
>
> **结论：可行，且这是当前架构下唯一能真正突破频率上限的路子。** 但必须先纠正一个认知偏差——本文第 1 节的实测数据表明，**求值从来不是瓶颈**，照现在的记账方式，本节所有 JIT 数字都救不了整体频率。

配套阅读：
- `docs/电路频率上限与100MHz路径.md`（四层取巧、各电路类型上限表）
- `docs/高频电路驱动物品重构计划.md`（P0–P6 阶段与实测入档）
- `docs/metrics.md`（改造一~二十四，所有性能数字的原始出处）

---

## 0. 一句话结论

| 问题 | 回答 |
|---|---|
| 子线程跑 JIT + 共享 LED 快照，架构可行吗？ | **可行**。JIT 求值器 `SWCircuitJit` 已完整实现并通过单测；共享内存与线程边界已设计（第 3 节）。 |
| 现在能不能直接上？ | **不能直接替代**。要先砍掉 GDScript 逐台记账（第 1 节，占每拍 99.8%），否则 JIT 跑多快整体都只有几百 Hz。 |
| 100MHz 能到吗？ | 按「虚拟频率」口径能（第 5 节）；按「每帧老实跑百万拍」的实算口径，**通用电路不能**，这是物理限制不是实现问题。 |

---

## 1. 先看真实瓶颈（重要，别跳过）

项目现有实测（headless，真实 `sw_robot_scene.tscn`，88 台 IO）：

| 环节 | 每拍耗时 | 占比 |
|---|---|---|
| **纯电路求值**（已是原生 `SWBitBatchEval`） | **12 µs** | **0.23%** |
| io 相位记账（GDScript） | 1712 µs | 33% |
| 方向链 `_step_dir_links`（GDScript） | 2876 µs | 56% |
| 其余（刷新/动作） | ~547 µs | 10% |
| **合计** | **5147 µs/拍** | 100% |

**推论**：把求值从 12µs 优化到 0，整体只快 0.23%。本方案里 JIT 的价值**不在于求值快**，而在于：

1. **把整个「跑电路 + 读输入 + 写输出」塞进一个 C++ 子线程**，主线程只做「读共享快照 + 刷色」——GDScript 记账被彻底移出热路径。
2. **线程与主线程解耦**：电路时钟不再被帧率拖累（现在每拍受 `_physics_process` 节奏限制）。

所以本方案的正确落点是「**记账下沉 + 线程解耦**」，JIT 只是下沉后的求值引擎。

---

## 2. JIT 求值器现状（已可直接用）

`gdext/src/sw_circuit_jit.{h,cpp}`，类 `SWCircuitJit`（`RefCounted`），已通过单测：

| 测试 | 状态 |
|---|---|
| `self_test()`：`add rax,rcx` 编码正确性 | PASS（742） |
| ALU 真值表（OR/XOR/MUX/CONST/NOT） | PASS |
| 4 位计数器 + 寄存器，20 拍序列 | PASS |
| 随机 DAG vs 参考模型，60 拍全 slot 对拍 | PASS（5 seed） |
| 吞吐量 | 见下表 |

### 2.1 实测吞吐（纯 AND/NOT DAG，8 输入）

| 门数 | 单相位（**纯组合**） | 两相位（**含 1 位寄存器**） | 代码体积 |
|---|---|---|---|
| 1000 | 3.78 MHz | 2.01 MHz | 21.3 KB |
| 5000 | 405 kHz | 198 kHz | 113 KB |
| 10000 | 200 kHz | **98 kHz** | 228 KB |
| 20000 | 98 kHz | 49 kHz | 458 KB |
| 50000 | 39 kHz | 20 kHz | 1.15 MB |

**两条硬结论**：

1. **0.5 ns/门，与门数线性相关**。瓶颈是取指带宽（约 23 字节/门，接近 L2→L1 吞吐），不是数据依赖。同一电路换不同拍数、换不同 chunk 大小，ns/门 完全不变——**没有可摊销的固定开销**。
2. **只要有一个 1 位寄存器，就走两相位，频率腰斩**。寄存器要「低相位算 D、高相位采沿」。

> ⚠️ 你原话「clk 只能到 100k 左右」：**10000 门带寄存器正好 98 kHz**——和现状持平。本方案不靠优化求值突破，靠第 1 节的记账下沉 + 第 5 节的虚拟时钟。

### 2.2 已做的优化（不要再重复踩）

- `emit_mem_disp32` 按位移选 disp8/disp32，省 ~2 字节/访存。
- 去掉全部冗余掩码（不变量：buf 里每个 slot 恒为 0/1）。
- 2 源门用 `alu8_mem`（`and/or/xor al,[m8]`），4 条指令 → 3 条。
- 纯组合电路走单相位，序言不建 `prev/state` 指针，每拍无快照。
- **稀疏快照**：`prev` 只快照 `reg_c ∪ reg_d ∪ clk_slots`（消费者只有 `PI_REG`/`PI_COUNTER`），槽数从 `slot_count` 降到寄存器数。代码更小、I-cache 更友好（实测时间收益≈0，因为瓶颈在取指，但**别回退成整表 memcpy**）。
- 拍数改为 32 位读写（原 `param[8]` 单字节，上限 255，批量跑会被截断）。

### 2.3 已知语义约束（编译期强制）

| 约束 | 报错信息 |
|---|---|
| 组合环禁入 | `组合环：门 N 读 slot X，而它要到门 N 才写` |
| 一槽多驱动 | `slot N 被重复驱动（CLOCK）` |
| 前向引用禁入 | 同组合环 |
| 单门多源 AND | > 4 源直接报错（`s0..s3` 四个源位） |
| slot 上限 | `MAX_SLOTS = 262144` |

**注意**：`slots` 里每个 **INPUT 元件占一个 slot，但不要写进 gates 表**——`gates` 只放门，输入由 `in_slots` 直接声明。

---

## 3. 线程与共享内存设计

### 3.1 分层

```
主线程（Godot _process / _physics_process，60Hz）
  │  ① 每帧读 LED 快照（零拷贝，只 memcpy 输出区）
  │  ② 玩家操作时原子提交新输入
  ▼
共享缓冲区（VirtualAlloc，非 PackedByteArray）
  ▲  seq 发布协议（第 3.3 节）
  │
子线程（std::thread，独立于 Godot 帧循环）
     ③ run(chunk_cycles) 批量推进，写 out 区并发布序号
```

### 3.2 为什么不能用 `PackedByteArray` 共享

Godot 的 `PackedByteArray` 是**写时复制 + 引用计数**对象，跨线程传引用会：
- 主线程 `get_state()` 触发 COW 拷贝，子线程继续写原始内存 → 撕裂；
- 引用计数未加锁，并发析构 → 崩溃。

**正确做法**：GDExtension 内部 `VirtualAlloc` 一块裸内存（`SWCircuitJit` 已如此），GDScript **永远只拿拷贝**（`get_outputs()` 返回新 `PackedByteArray`），或通过新增的原生接口读。

### 3.3 输出发布协议（防撕裂）

LED 输出是 8~几十字节。如果主线程读到一半子线程写入，会看到「上半新、下半旧」的假状态，画面闪。

```cpp
// 共享区结构（一条 cacheline 对齐）
struct SharedOut {
    std::atomic<uint32_t> seq;   // 偶数=稳定，奇数=正在写
    uint8_t led[kMaxLed];        // LED 值区
};
```

- **子线程写完**：`seq.fetch_add(1)` → 写 led → `seq.fetch_add(1)`（odd→even）。
- **主线程读**：`s0 = seq.load(); if (s0 & 1) skip; 读 led; s1 = seq.load(); if (s0 != s1) 重读`。
- 主线程最多重试 2 次，失败就用上一帧缓存——**60Hz 下丢失一帧 LED 无人能察觉**。

### 3.4 子线程生命周期（必须做，否则退出崩溃）

```cpp
// SWCircuitRunner（新增类，持子线程）
~SWCircuitRunner() { stop(); }

void stop() {
    if (!running_.exchange(false)) return;
    cv_.notify_all();               // 唤醒等待
    if (th_.joinable()) th_.join(); // 必须 join，否则进程退出时 std::terminate
}
```

**坑**：Godot 的 `_notification(NOTIFICATION_PREDELETE)` 在 GDScript 侧不可靠，必须在 C++ 析构里兜底。`RefCounted` 被 GDScript 释放时若子线程还活着 → 崩溃。

### 3.5 频率控制：固定节奏全速跑

```cpp
void worker_loop() {
    while (running_) {
        runner_->run(chunk_cycles);   // 建议 1000~10000 拍
        publish_outputs();            // 发布 LED 快照
        std::this_thread::sleep_for(std::chrono::microseconds(gap_us));
    }
}
```

- `chunk_cycles` 越大，发布越稀、主线程看到的 LED 变化越粗，但子线程效率越高。
- **60 FPS 下，玩家感知的 LED 刷新率 = 帧率，与 chunk 无关**。所以 chunk 可取大（如 10000），把 CPU 时间让给主线程。
- `gap_us` 用来给主线程留 CPU：建议先给 0，测出主线程帧耗时涨幅后再加。

---

## 4. GDScript 侧接线（可粘贴）

```gdscript
extends Node

var _runner: SWCircuitRunner   # 新增原生类，内部持 SWCircuitJit + 子线程
var _last_leds := PackedByteArray()

func _ready() -> void:
    _runner = SWCircuitRunner.new()

func start_circuit(jit: SWCircuitJit, chunk := 10000) -> void:
    # compile 必须在主线程做（VirtualAlloc + 代码生成），然后交给子线程跑
    _runner.start(jit, chunk)

func _process(_dt: float) -> void:
    if _runner == null or not _runner.is_running():
        return
    var leds := _runner.get_led_snapshot()   # 内部走 seq 协议，返回稳定快照
    if leds == _last_leds:
        return                                # 无变化不刷色（省渲染）
    _last_leds = leds
    _apply_led_to_visual(leds)

func _apply_led_to_visual(leds: PackedByteArray) -> void:
    # 只刷「状态真的变了」的元件
    for i in range(leds.size()):
        var on := leds[i] != 0
        if _led_state_cache.get(i, -1) != int(on):
            _led_state_cache[i] = int(on)
            _set_block_visual(i, on)

func _exit_tree() -> void:
    if _runner != null:
        _runner.stop()   # 必须显式停，别只依赖析构
        _runner = null
```

### 4.1 输入提交（主线程 → 子线程）

```gdscript
func _on_player_input_changed(switches: PackedByteArray) -> void:
    _runner.submit_inputs(switches)   # 内部用「双缓冲 + 序号」一次性切换，不逐字节写
```

**关键**：输入不能直接写子线程正在读的内存。用两份输入缓冲 + 原子索引切换：子线程每 chunk 开始时 `active = !active`，读旧缓冲；主线程写 `!active` 那份。

---

## 5. 频率口径与 100MHz

### 5.1 三个频率概念（必须区分）

| 口径 | 定义 | 典型值（10000 门带 1 位寄存器） |
|---|---|---|
| **求值频率** | CPU 真逐相位算的拍/秒 | 98 kHz |
| **虚拟频率** | 可观测输出「表现得像」多少 Hz | 任意（查表/闭式） |
| **玩家感知频率** | 画面/物品实际变化率 | ≤ 60 Hz（帧率） |

### 5.2 100MHz 的正解

沿用 `docs/电路频率上限与100MHz路径.md` 的结论，本方案在其上补齐「记账下沉」：

1. **求值下沉到子线程**（本方案）：把 io 相位、方向链记账搬进 `SWCircuitRunner` 的 C++ 循环，消除 GDScript 逐台开销——这是 99.8% 的耗时来源。
2. **可识别电路用快进**（已有 `SWFastForward`/`SWChainPeriodFF`）：计数器、短周期闭环直接跳 K 拍，O(1)。
3. **不可快进的深反馈链**：只能靠 1+2 提升真实 Hz，**上不到 100MHz**——诚实结论，别承诺。
4. **感知抽稀**：LED 刷色本来就每帧一次，与电路内部频率解耦。

### 5.3 本方案能带来的预期改善（基于实测外推）

| 项 | 现在 | 下沉后（预期） | 依据 |
|---|---|---|---|
| 每拍 GDScript 记账 | 4588 µs | ~0 | 搬进 C++ |
| 每拍求值 | 12 µs | 12 µs（子线程，与主线程并行） | JIT 实测 |
| 主线程每帧额外开销 | — | ≤ 50 µs（读快照 + 刷色） | 输出数 × 单次比较 |
| 真实 Hz（88 台） | ~194 Hz | **受子线程 JIT 吞吐限制** | 见 2.1 |

---

## 6. 实施顺序（建议）

| 阶段 | 内容 | 验收 | 状态 |
|---|---|---|---|
| **S0** | 新增 `SWCircuitRunner`（C++）：持 `SWCircuitJit` + `std::thread` + `SharedOut`，接口 `start/stop/run_chunk/get_led_snapshot/submit_inputs` | 单测：100 万个 chunk 跑完不崩、线程能干净退出、快照 seq 协议无撕裂 | **✅ 完成**（38 断言 0 fail；100 万拍 182.6 ms / 547 万拍每秒；读快照 0.533 µs/次） |
| **S1** | 单电路原型：主线程建图 → compile → 子线程跑 → 读 LED 刷色 | 与 GDScript 逐拍仿真**逐拍对拍零差异** | **✅ 完成**（`test_jit_parity.gd`：18 存档 / 46 电路 / 32 拍全 slot 零差异，3.5 s） |
| **S2** | 把 io 相位记账搬进 runner（替代 `SWIoBatch.tick()` 的 GDScript 循环） | 88 台场景每拍 ≤ 12 µs 求值 + 记账，整体不再有 GDScript 逐台 | **⚠ 部分完成**（`SWIoBatchGlue.tick_beat`：写 clk + 组求值 + 读输出一次跨语言调用；对拍 4 用例 39 断言零差异；60 LED 的 io 记账 854 → 216 µs/拍（−75%）。**未达 12 µs**：p3 推右邻（82 µs）、逐台回写（35 µs）、每次调用的平面拼装+COW（~88 µs/拍）仍在 GDScript。详见 `metrics.md` 改造二十八） |
| **S2'** | 平面所有权 + 实体镜像下沉（`tick_beat` 不再传/收 9×subs 张平面，实体层不再逐台回写；左邻下标表也搬进 C++） | io 记账接近求值量级（~12 µs/拍 @88 台） | **⚠ 部分完成**（平面搬运集中化：`SWBitBatch.append_planes/take_planes`，io 记账 216 → 188 µs/拍 @60LED，固定开销 ~88 → ~66 µs/拍）。**完整所有权转移不做**：GDScript 位读写是 PackedArray 下标访问，平面搬到 C++ 后每次访问变跨语言调用反而更慢；可行路径只有「整拍 + 实体镜像一起下沉」，量级等同重写一套 io 引擎。**另：p3 推右邻（~70 µs）、逐台回写、方向链写回是同一类结构成本，S3 已把后者砍半** |
| **S3** | 方向链记账下沉 | 方向链 2876 µs → 接近 0 | **⚠ 部分完成**（扫描早已在 C++（改造二十四），本轮把**写回**也塌成一次类内调用：`SWIoSlot.push_input_raw` 一步完成「电平比对 + 平面位写 + `_lvl` 同步 + 真变判定」，`_collect_dir_sender_words` 内联直写复用缓冲，`sent` 镜像停写（切回时清空重推）。60LED dir 两相 **200 → 100 µs/拍（−50%）**，单条变更 link 9.4 → 3.6 µs；combo 整拍 360.7 µs/拍（同 run 默认 1777.7，−79.7%；S2' 时同档 488.9 属另一次运行，仅供参考）。**未到「接近 0」**：还剩 write 72 / collect 25.5 / scan 3.1，再下沉需要传平面（pack+detach 32 µs/拍）只净赚 40 µs，真正的解是「整拍 + 实体镜像」同下（同 S2' 结论）。详见 `metrics.md` 改造二十九） |
| **S2''/S3'** | **整拍 + 实体镜像一起下沉**（S2' 与 S3 的共同结论落地）：一相位六件事（写 clk / 逐组求值 / 读输出 / 方向链推送 / p3 推格 / 脏组回算）收成**一次**跨语言调用；台→组/位号、名字→平面段、左邻、方向链收发段与 sent、`_lvl` 语义镜像全搬进 C++ | 对拍逐拍零差异 + 总账明显下降 | **✅ 完成（默认关灰度）**（新增 `SWBeatGlue`（`gdext/src/sw_beat_glue.{h,cpp}`），`SWIoBatchGlue` 暴露 `tick_naked` 复用同一份 `_tick_all`。60 LED 整拍 **355 → 241.9 µs/拍（vs combo −31.9%；vs 线上默认 1756.5 −86.2%）**，10 LED 175.3 → 96.9（−44.8%）。`test_beat_full` 8 用例 17 断言全零差异 + 20 个 dir/io/robot 文件回归全 PASS。**仍未到「12 µs @88 台」**：剩下的大头是平面搬运与 COW（LED 模板 `slots=1012` → 73 KB/相位 × 3 次拷贝，与台数无关）+ 逐台实体字段回写；再往下只能把平面所有权真移进 C++，而那会让 GDScript 位读写全变跨语言调用（改造二十八已验证更慢）。另：建表已拆两段（静态半按实体集合代次 / 动态半按 `_dir_gen`，C++ `update_links` 增量换），消除「机器人每走一格重建整表 1586 µs」的陷阱；移动时仍要重建方向链表 ~910 µs，与默认 `dir_gather` 路径的 1117~1997 µs 同源，不在本阶段范围。详见 `metrics.md` 改造三十） |
| **S4** | 灰度开关 `runner_enabled`，默认关，对拍通过后开 | 回退开关必须存在 | 待做 |

**每阶段硬约束**（沿用项目既有纪律）：
- 一个回退开关，默认关灰度；
- 对拍零差异才允许默认开；
- 数字入档 `docs/metrics.md`；
- 不允许为提速牺牲语义（尤其寄存器上升沿语义）。

---

## 7. 风险清单

| 风险 | 后果 | 对策 |
|---|---|---|
| 子线程未 join 就析构 | 进程退出崩溃 | C++ 析构里强制 `stop()`；`_exit_tree` 显式调 |
| LED 撕裂 | 画面闪烁 | seq 协议 + 主线程失败时用上一帧缓存 |
| 输入竞态 | 电路读到半新半旧输入 | 双缓冲 + 原子索引切换 |
| 子线程吃满 CPU | 主线程掉帧 | `gap_us` 让出 + 降优先级（`THREAD_PRIORITY_BELOW_NORMAL`） |
| 改图时电路在跑 | 读已释放机器码 | 改图 = `stop()` → `compile()` → `start()`，三步串行 |
| `VirtualAlloc` 失败 | compile 返回错误 | `get_errors()` 已有；必须检查 `compile() != OK` |
| 与现有 88 台体系并存 | 双份状态不同步 | 灰度开关二选一，不混跑 |

---

## 8. 不要做的事（本轮已验证的负结果）

1. **不要继续优化 JIT 求值**。0.5 ns/门 是取指带宽硬限，稀疏快照、指令合并都试过，收益≈0。**瓶颈在记账，不在求值。**
2. **不要试图单相位跑带寄存器的电路**。寄存器语义要求「低相位算 D、高相位采沿」，砍掉高相位会改变电路可见行为。
3. **不要用 `PackedByteArray` 做跨线程共享**。COW + 引用计数，必崩。
4. **不要承诺「每帧老实跑 167 万拍」**。物理上做不到；虚拟频率口径才是正解。
5. **不要用深串行链做基准**。纯 ALIAS 串行链实测 3.9 ns/门（store→load 转发延迟），比随机图慢 3 倍——真实电路的长进位链会显著慢于本文表格数字。

---

## 9. 附：实测环境

- Godot 4.7.2.stable.official
- Windows x64，MSVC（`gdext/build_msvc.ps1`，Release）
- 单测命令：`Godot_v4.7.2-stable_win64_console.exe --headless --path F:\godot\无限地图 -s res://_jit_test.gd`
- 基准脚本：`_jit_phase_cmp.gd`（单/两相位对比）、`_jit_thread_test.gd`（子线程 + 主线程读快照）、`_jit_bool.gd`（纯 AND/NOT 规模扫描）