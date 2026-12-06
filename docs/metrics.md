# 性能验收报告

## 改造一：信号纹理驱动 GPU 着色

### 架构变更

- **时钟 tick 路径**：从 O(chunk 几何重算) 降为 O(翻转 net 数) 增量纹理写入
- **custom_data 格式**：从 `[rect.x, rect.y, rect.w, rect.h]` 改为 `[style_id, net_id, flags, 0]`
- **新增纹理**：
  - `styleTex`（`SWStyleTexture`）：1×N 像素，N = 已注册 region 数（动态，由 `build_from_registry` 决定），FORMAT_RGBAF
  - `signalTex`（`SWSignalTexture`）：65536×1 像素，FORMAT_RGBAF（每 net 一列，RGBA 编码信号颜色）
- **shader 采样**：片段着色器通过 `custom_data.x` 查 styleTex 取 atlas UV rect，通过 `custom_data.y` 查 signalTex 取信号颜色

### 性能指标

| 指标 | 改造前 | 改造后 | 备注 |
|------|--------|--------|------|
| `getRenderParts`/tick | O(chunk 全部建筑) — 每次 calBuffer 遍历 `curMapData` 全量调用 | 0（tick 期间不再调用） | tick 仅写 signalTex 像素，不触发几何重算；`_renderPartsDirty` 脏标记缓存保证仅几何层事件（放置/删除/旋转/连接）时重建 |
| `drawMap`/tick | 每 tick 调用（时钟翻转→区块重绘→全量 calBuffer） | 0（tick 期间不再调用） | tick 路径不经过 `drawMap`；仅在几何层变更（`_refreshChunkContent`/`process_load_chunk`）时调用 |
| `signalTex flush`/tick | N/A | O(1) texture.update（脏时） | `flush()` 每帧最多一次 `texture.update`，写入量 = O(翻转 net 数) 像素 |
| 帧率 | 待测 | 目标 ≥55 fps | 需实测，性能面板 `SWPerformanceMonitor` 已含 FPS 颜色阈值（≥55 绿/≥30 黄/<30 红） |
| ping-pong buffer 大小 | 单 buffer，每帧 realloc + 清零 | 2 × `maxInstances × 16 × 4` 字节/chunk | 见下方计算 |

### Ping-Pong Buffer 大小计算

```
CHUNK_SIZE        = 16
n                 = 16 × 16 = 256
MAX_RENDER_PARTS  = 6
maxInstances      = 256 × 6 = 1536
float/实例        = 16（use_colors=true：transform 8 + color 4 + custom_data 4）
单 buffer 字节    = 1536 × 16 × 4 = 98,304 B ≈ 96 KB
ping-pong 总字节  = 2 × 96 KB = 192 KB/chunk
```

### 纹理内存开销

| 纹理 | 尺寸 | 格式 | 大小 |
|------|------|------|------|
| `styleTex` | styleCount × 1 | RGBAF | styleCount × 16 B（通常 < 1 KB） |
| `signalTex` | 65536 × 1 | RGBAF | 65536 × 16 B = 1 MB |

### 静态计数器

为验收测试添加了以下静态计数器（不持久化，进程内有效）：

| 计数器 | 位置 | 说明 |
|--------|------|------|
| `SWBuildCompoentRenderable.s_get_render_parts_call_count` | `circuit/build_compoent/sw_build_compoent_renderable.gd` | `getRenderParts()` 被 `calBuffer` 调用的累计次数 |
| `SWMultiMeshInstance2D.s_draw_map_call_count` | `render/sw_multi_mesh_instance_2d.gd` | `drawMap()` 被调用的累计次数 |

测试时可在任意时刻读取这两个 static var 的值进行断言。

### 测试场景

> 待补充：实际运行后填入具体数据

- 电路规模：_待补充_
- 时钟数量：_待补充_
- 电线密度：_待补充_
- 实测帧率：_待补充_
- `getRenderParts` 调用数/tick：_待补充_
- `drawMap` 调用数/tick：_待补充_
- `signalTex flush` 次数/tick：_待补充_

---

## 改造二：电路求值切 IR（T2.5 getValue 切 slot + push 化，M6）

### 架构变更

- **求值后端**：从「`getValue` 递归 pull 表达式树」切换为「查询编译后扁平 IR 的 slot 值 + push 传播」，由 `SWCircuitControl.useIR` 单开关回退。T2.5 落地时默认 `false`（对拍灰度），T2.6 起默认 `true`（IR 为主路径）。
- **寄存器时序唯一真相**：`OP_LATCH` 经 `latch_meta[slot]` 直读组件 `qState`（弃用 `_latch_prev` 双缓冲死机制）。
- **段式增量编译**：`SWBoolCompiler` 实例跨批次复用（slot/指令全局递增不重置），`segments[circuitID] -> {start,end,builds}` + `slotMap[build.id*4+dir] -> slot`；`SWBoolProgram.evaluate_range(start,end)` 区间不动点迭代（`MAX_SETTLE=64`）。
- **push 化**：`buildSignalChanged` 拆两趟（Pass A 结构 BFS → `evaluate_range` 刷新 slot → Pass B `reCalSignals` 读新 slot → `_pushDriverNets` 写回 net + 传播电线）。wired-AND 多驱 net 复刻树「末位驱动者胜」语义，并无条件刷新电线（修正 `OP_OUT` 预写 `net.curSignal` 使旧守卫恒假的电线陈旧 bug）。
- **本期不删树**：`SWCircuitStruct.args` 树退役留待对拍长期稳定后另做；`useIR=false` 回退路径与主路径同受 GUT 保护。

### 静态计数器

| 计数器 | 位置 | 说明 |
|--------|------|------|
| `SwCommon.evalStructCallCount` | `com/sw_common.gd` | `EvalStruct`（树 pull）被调用的累计次数，进程内有效 |

### 验收结果（GUT headless 全量）

| 用例 | 结果 | 证据 |
|------|------|------|
| `test_ir_tick_bypasses_evalstruct` | PASS | `useIR=true` 事件/tick 路径 `evalStructCallCount` delta = **0**（树求值完全旁路） |
| `test_parity_adder_save`（纯组合、电线密集） | PASS | 逐拍双跑（开关翻转 + 24 拍时钟）**零差异** |
| `test_parity_counter_save`（含寄存器时序） | PASS | 逐拍双跑 **零差异** |
| `test_parity_selfcheck_tree_vs_tree` | PASS | tree-vs-tree 自对拍证明测试方法学确定性 |
| `verilog_parity_test` | PASS | 3 tests / 868 asserts（emit 适配非-LED `OP_OUT` 跳过后不回归） |
| `test_circuit_led` + `test_ir_out_slots` | PASS | 2 tests / 852 asserts（适配 latch_meta/新 `OP_LATCH` 语义） |

对拍门禁口径：快照比较可观测功能态（非争议建筑 `signal_state`、寄存器 `qState`、单驱 net `curSignal`），排除两类「最后写回者胜」的纯视觉歧义——① wired-AND 多驱争议 net 的原始 `curSignal` 及其电线；② 交叉电线 WIRE_BRIDGE 单 `signal_state` 字段跨 `v_net`/`h_net` 两 net 且电平不一致时的着色。两 net 各自 `curSignal`（单驱）仍独立比对，功能覆盖不受影响（详见 `docs/specs/SPEC-02-IR与Verilog.md` §5）。

### 对拍调试期定位并修复的真实编译器 bug

1. `_emit_nary` 多输入 NAND 级联：`NAND(NAND(a,b),c)=(a&b)|~c ≠ NOT(a&b&c)` → 改为链式恒 `OP_AND` + 末尾单个 `OP_NOT`。
2. 空 args NAND/NOT 常量：树 `OP_NAND = 1 - EvalArgsAnd`，空 args `→ 1`；编译器原发 `_emit_const(0)` → 改 `_emit_const(1)`。修复后「逐表达式节点 slot 值 == 树 pull 值」差异归零。
3. wired-AND 多驱 net push 写回顺序 → 取 `getDrivers()` 末位驱动者（复刻树 last-writer）。
4. 事件后电线视觉陈旧（`OP_OUT` 预写 `net.curSignal` 使 `_pushDriverNets` 守卫恒假跳过电线）→ 无条件写回并传播。差异由 36 拍降至 0（含 WIRE_BRIDGE 交叉歧义纳入排除口径后）。

---

## 改造二·续：T2.6 拓扑序发射 + 单趟收敛

### 架构变更

- **编译期拓扑排序**：`SWBoolCompiler._topo_sort_builds()` 基于 `noticeMap` 做 Kahn 排序，按依赖顺序发射指令。时序元件（`isSequential()`，如寄存器）的**出边不计入组合依赖图**，与 `detect_combinational_loops` 口径一致，使「计数器 Q→adder→D→Q」这类合法时序反馈不会被误判成组合环而整段踢出拓扑路径。
- **段元数据新增 `iters`**：`segments[circuitID] = {start, end, builds, iters}`。无组合环的段 `iters=1`（单趟即收敛）；任一建筑被 `in_loop` 标记的段仍为 `MAX_SETTLE=64`，保留不动点迭代以匹配树 pull 语义。
- **运行时按 `iters` 分派**：`SWBoolProgram._run_span(start,end,iters)`，`iters<=1` 直接单趟 `_evaluate_span`，跳过 `prev = _slots.duplicate()` 与数组比较；`buildSignalChanged` / `evaluate()` 均从段元数据读取 `iters`。
- **主路径开关**：`useIR` 默认改为 `true`。此前默认 `false`，导致 IR 编译器（连同本节的拓扑排序优化）在游戏运行时从未被调用，实测帧率无变化——优化必须与开关切换同时生效才有意义。

### 收益口径

单个事件/时钟拍对一段电路的求值次数由 `≤64` 次降为 `1` 次；表达式树 pull（`SwCommon.EvalStruct`）调用在 `useIR=true` 下恒为 0（`test_ir_tick_bypasses_evalstruct`）。

### 验收结果（GUT headless）

| 用例 | 结果 |
|------|------|
| `ir_parity_test`（含 tree-vs-IR 双跑对拍，`useIR` 默认已开） | PASS：6 tests / 862 asserts / 13.2s，加法器 + 计数器存档逐拍零差异 |
| `test_circuit_led` + `test_ir_out_slots` | PASS：2 tests / 852 asserts |

`test_ir_out_slots` 的 Fix-4A 语义随之调整：用例内先显式 `useIR=false` 再加载存档以验证「关闭时不编译」，同时新增断言校验默认值为 `true`。

---

## 改造二·续：T2.7 变化驱动的事件路径

### 动机（4 个 8 位计数器实测 15 帧的分析器数据）

`useIR` 打开后，`SWBoolProgram.evaluate_range` 只占 **1.98ms/4 次**，但 `buildSignalChanged` 仍要 35.93ms——时间全花在「把整条下游闭包重跑一遍」上：

| 热点 | 每帧调用数 | 说明 |
|------|-----------|------|
| `_pushDriverNets` | 18.86ms / 4 次 | 遍历闭包内每个建筑的每个引脚 net，无条件写回并刷电线 |
| `reCalSignals`（Pass B） | ~13ms / 756 次 | BFS 闭包里每个 LED/非门/寄存器都重跑，即使它的 slot 值没变 |
| `isRenderPartsDirty` | 9176 次 | 正比于 `notifyPosArr` 长度（闭包大小），不是正比于真正变化的建筑数 |
| `SWBuildWire.setValue` / `getCircuitCompoent` | 8584 次 | 电平没变的 net 上的电线也被重复 setValue |

### 架构变更

- **求值期记录变化集**：`SWBoolProgram._evaluate_span` 每条写 `_slots[d]` 的指令先比较旧值，变化才写入并把 slot 记入 `changed_slots`；`OP_OUT` 在 `net.curSignal` 真被改写时把该 net 记入 `dirty_nets`。
- **slot → 归属建筑反查表**：编译器登记 `slotMap` 的同时调 `_prog.add_slot_owner(src_slot, build)`（一个 slot 可多归属，用数组）。
- **Pass B 改为变化驱动**：`SWCircuitControl._collect_changed_builds()` 由 `changed_slots` 反查建筑，类型口径与原 BFS 过滤一致（LED / 1bit 寄存器 / 非门），并排除事件源自身。
- **push 改为 net 驱动**：`_pushDirtyNets(dirty_nets)` 直接遍历电平变化的 net（入口不能是「候选建筑的引脚 net」，否则驱动者被类型过滤挡掉时其电线会漏刷新）；单 net 写回逻辑抽成 `_applyNetDriver()`，编译后的全量传播 `_pushDriverNets(builds)` 仍走原路径（首次必须无条件刷）。
- **signalTex 上色同步收窄**：`_paintNet()` 只处理 `dirty_nets` ∪ 候选建筑的引脚 net（树模式保持整条闭包）。

### 语义等价性依据

IR 段求值已在 Pass B 之前把全部 slot 收敛到终值（T2.6 拓扑序单趟），因此「本拍值未变化的建筑重跑 reCalSignals」只可能得到与上一拍相同的 `signal_state`，跳过它不改变可观测状态。寄存器的边沿检测只依赖自身 `curClk/curD` 采样，跳过无变化的拍与旧行为一致。

### 验收结果（GUT headless）

| 用例 | 结果 |
|------|------|
| `ir_parity_test` + `test_circuit_led` + `test_ir_out_slots` | PASS：6 tests / 862 asserts / **10.6s**（T2.6 时 13.2s），加法器与计数器存档逐拍双跑仍零差异 |
| `verilog_parity_test` | PASS：3 tests / 868 asserts |

### 剩余瓶颈（下一步）

事件路径收窄后，剩余耗时集中在渲染侧重建：任一非门/LED 换贴图就把整个 chunk 走 `drawMap` → 工作线程重填块内所有建筑的实例缓冲（`_buildRenderParts` 53 次、`getRenderParts` 724 次）。方向是**按建筑增量补丁实例**：为 chunk 记录 `build → [起始实例号, 数量]`，视觉变化时只覆写该建筑那几行 float，不再整块重算。（已由 R3.1 落地，见下）

---

## 改造三：R3.1 按建筑增量补丁实例行

### 动机（16 个计数器实测 10 帧的分析器数据）

| 热点 | 耗时/调用数 | 说明 |
|------|------------|------|
| `getRenderParts` | 241.23ms / 6601 次 | 一个非门换贴图 → 整块所有建筑都重取部件 |
| `_buildRenderParts` | 232.30ms / 442 次 | 真正失效的缓存重算 |
| `_get_instance_color` | 69.30ms / 6602 次 | 填充循环里的常数开销（ByContent 分支恒不成立却仍走函数调用） |
| `GetWireColor` | 18.52ms / 1053 次 | 每次调用新建两个 Color 的数组 |
| `getComponent` / `get_style_id` | 4.65ms / 6603、4.20ms / 1880 | 同上，正比于整块建筑数 |
| `evaluate_range` | 12.14ms / 16 次 | 电路侧已不是瓶颈（对比渲染侧 240ms 量级） |

### 架构变更

- **实例区间登记表**：`SWMultiMeshInstance2D` 在整块填充时记 `_instRanges[build] = [起始实例号, 部件数]`，并记 `_lastShowCount` 与登记时的缓冲代次 `_rangesBufferIndex`。
- **补丁下发链**：`SWBuildLayer._refreshDirtyBuildChunks` 按 chunk 分组脏建筑 → `SWDrawManager.updataChunks(chunkPosArr, patchMap)` → `_refreshChunkContent(chunkPos, patchBuilds)` → `drawMap(mapData, false, patchBuilds)`。
- **工作线程分支**：`calBuffer` 的 ByContent 分支先问 `_can_patch()`；命中则只对补丁建筑调 `getRenderParts()` + `_write_parts()` 覆写各自实例行，`showCount` 沿用 `_lastShowCount`；未命中退回整块重填并重新登记区间。
- **保守退回条件**（计入 `s_patch_bail` 原因）：非 ByContent / 无补丁建筑 / 无区间记录 / 上次填充为空 / 缓冲代次不符 / 补丁建筑没有区间（新增或 chunk 内容变过）/ 实例容量溢出 / 部件数变化。
- **代次失效点前移**：`drawMap` 收到整块重填请求时立即置 `_rangesBufferIndex = -1`。工作线程可能把「整块重填 + 后续补丁」两次 post 合并处理（semaphore 计数 >1 时数据以后者为准），旧代次记录会让补丁退回整块重填，而不是写到一块从未填充的 buffer 上。
- **实例池复用**：`reUse()` 清空 `_instRanges` / `_pendingPatchBuilds` / `_lastShowCount` / `_rangesBufferIndex`。
- **常数开销清理**：`_get_instance_color` 在填充循环内内联为 `buildState.mask_color`；`SWStyleTexture` 的 rect→styleId 键从 `"x,y,w,h"` 字符串改为规范化 `Rect2`（去掉每次调用 `"%d,%d,%d,%d" %` 的格式化）；`SwCommon.GetWireColor` 按 wireName 缓存复用返回数组。

### 静态计数器

| 计数器 | 位置 | 说明 |
|--------|------|------|
| `SWMultiMeshInstance2D.s_patch_hit_count` | `render/sw_multi_mesh_instance_2d.gd` | 增量补丁分支被命中的次数 |
| `SWMultiMeshInstance2D.s_full_refill_count` | 同上 | ByContent 整块重填次数 |
| `SWMultiMeshInstance2D.s_patch_bail` | 同上 | `Dictionary<原因, 次数>`：补丁退回整块重填的原因分布 |

### 验收结果（GUT headless）

新增 `test/render/test_r31_patch.gd::test_render_patch_matches_full_refill`，口径是**补丁产物必须与整块重填逐浮点一致**：

1. 加载 `计数器2` 存档 → 把视口对准「事件会标脏」的 chunk → 断言发生整块填充（区间登记完成）；
2. 连续按/松开关驱动 `_refreshDirtyBuildChunks` → 断言 `s_patch_hit_count` 增加（补丁路径真的被走到，不是全程退回重填）；
3. 快照各区块 `multimesh.get_buffer()` → 调 `flush_and_update_chunks` 强制整块重填 → 再快照，断言可见实例数相同且逐浮点首个差异下标为 -1。

| 用例 | 结果 |
|------|------|
| `ir_parity_test` + `test_circuit_led` + `test_ir_out_slots` + `test_r31_patch` | PASS：7 tests / 872 asserts / 13.5s |
| `verilog_parity_test` | PASS：4 tests / 878 asserts / 2.7s |

### 测试事件源的选择口径（踩过的坑）

`计数器2` 存档手动打拍（`clock.onPressed(true)` 反复翻转）**不会改变任何 LED/非门/寄存器的外观**：IR 与树两条后端的 `isRenderPartsDirty()` 计数同为 0（电线 HIGH 数会变，说明信号确实传播，只是该存档的寄存器在本驱动序列下不产生可见边沿）。因此渲染侧验收必须用**开关**作为事件源——按下/松开必然切换开关自身贴图并连带下游非门/灯泡换贴图。

## 改造三·续：R3.2 换贴图原地补丁 + T2.8 拍内合并 push

### 动机（R3.1 落地后的分析器数据，16 个 8 位计数器）

R3.1 把「一个建筑换贴图 → 整块重填」收窄成「只覆写该建筑的实例行」，`getRenderParts` 调用数从 6601 掉到 1429，但时间没跟上：

| 热点 | 单帧耗时/调用数 | 说明 |
|------|----------------|------|
| `_buildRenderParts` | 533.32ms / 789 次 | 换贴图只是 body part 的 rect 变了，却重建整份 parts（引脚+底座+主体，每 part 一个 8 键字典） |
| `_can_patch` | 430.44ms / 122 次 | 内含第一次 `getRenderParts()`，脏建筑的整份重建实际发生在这一行 |
| `buildSignalChanged` | 64.01ms / 16 次 | 16 个时钟各跑一次，下游 net 高度重叠 |
| `_pushDirtyNets` + `_applyNetDriver` | 26.47 + 26.04ms / 719 次 | 同一 net 一帧内被解析驱动者、刷电线多达十几次 |
| `SWBuildWire.setValue` / `getCircuitCompoent` | 5.76 + 2.99ms / 1430 次 | 电线 `signal_state` 反复重写 |

### R3.2：把「换贴图」从结构性失效里拆出来

- `SWBuildCompoentRenderable` 新增 `_bodyRectDirty` 与 body part 区间（`_buildRenderParts` 记录 `_bodyPartsStart/_bodyPartsCount`）。`getRenderParts()` 在无结构性脏、只有 bodyRect 脏时走 `_applyBodyRect()`：只复制指针数组 + 为主体 part 新建字典，引脚/底座部件原样复用。
- LED / 非门 / 1bit 寄存器 / 按钮的 `buildStateChanged` 改调 `markBodyRectDirty()`（原来是 `markRenderPartsDirty()`）。
- **线程安全口径**：已发布的 parts 数组及其部件字典一律视为只读——工作线程可能正拿着上一份快照填 buffer。因此视觉补丁用 copy-on-write，绝不原地改已发布的字典。
- 结构性失效的入口补齐：`in_loop` 改为带 setter 的属性（翻转即整份重建，环路红是烘进引脚/底座颜色的），`resetBuildState()`（重编译会换引脚 net、重置 drawRect）也标结构脏。
- `SWBuildLayer._refreshDirtyBuildChunks` 去掉收集后再次 `markRenderPartsDirty()` 的那行：它会把刚登记的视觉补丁升级成整份重建，且标记本就由 `getRenderParts()` 消费时清除。

### T2.8：一拍内的 push/上色合并

- `SWCircuitControl.beginTick()/endTick()`：`SWBuildLayer._process` 的时钟分支把整拍 16 个事件包起来。
- **push 不能延后**：`_applyNetDriver` 写回的 `net.curSignal` 是同拍后续事件 `OP_INPUT` 的输入，必须逐事件写。能延后的只有两个纯输出：电线 `signal_state` 写回与 signalTex 上色（纹理每帧只 flush 一次，拍内中间翻转本来就不成像）。
- `_queueNetVisual()` 按 net 去重登记，`endTick` 统一执行；`_paintVisuals()` 同理把「电平变化 net ∪ 候选建筑引脚 net」合并成一次带 `updated_nets` 去重的上色。
- `_pushDirtyNets` 里给单驱 net 开快速通道：`OP_OUT` 已把同一 slot 值写进 `curSignal`，无需再回溯 `slotMap`，直接登记电线。多驱（wired-AND 末位胜）仍逐次解析。
- **写序不变量（踩过的坑）**：同一条电线会同时出现在多条 net 的 `wireGroup.wireBuilds` 里（`计数器2` 存档实测 84 条，交叉电线 WIRE_BRIDGE 的两组都把它算进去），电线只有一个 `signal_state` 字段，谁最后写谁胜。合并到拍尾时若按「首次出现」排序就会与逐事件顺序不一致（实测奇数拍出现 30+ 条电线终值不同）。因此 `_tickNetSignals` 采用 `erase + 重新赋值`，使应用顺序等于「最后一次触碰」的顺序，与逐事件完全同序。

### 验收结果（GUT headless）

| 用例 | 结果 |
|------|------|
| `ir_parity_test`（新增 tick-batch 对拍）+ `test_circuit_led` + `test_ir_out_slots` + `test_r31_patch` | PASS：默认 3 tests / 862 asserts；IR 对拍 8 tests / 878 asserts / 16.3s |
| `verilog_parity_test` | PASS：4 tests / 878 asserts / 2.7s |

新增用例 `test_parity_tick_batch_matches_per_event`：同一存档、同一事件序列，A 轮逐事件 push、B 轮整拍 `beginTick/endTick` 合并 push，逐拍快照（全部非争议建筑 `signal_state` + 寄存器 `qState` + 单驱 net `curSignal`）零差异——这条用例正是上面那个写序不变量的守门人。

### 剩余瓶颈（下一步）

- 工作线程侧：`_can_patch` 仍要为每个待补丁建筑取一次 parts；主体 part 已免重建，引脚 part 的字典分配在结构性重建时仍是 8 键/个。方向是把 part 从 `Dictionary` 换成扁平 `PackedInt32Array`/结构体数组，或让 body 的 style_id 直接由 `net_id` 同类的 custom 通道下发。
- 主线程侧：Pass B 的 `reCalSignals` 与 `_collect_changed_builds` 仍按事件跑（时序语义要求），`evaluate_range` 已是查表级开销。
- 每个 chunk 实例各持有一个 `Thread`，视口内区块多时线程之间抢 CPU；方向是收敛成固定大小线程池 + 按 chunk 排队。

## 改造三·续二：R3.3 主体 style 单浮点覆写

### 动机（R3.2 + T2.8 之后的分析器数据，16 个 8 位计数器）

主线程基本清空了：`SWBuildLayer._process` 从 106.03ms 掉到 **0.43ms**，`buildSignalChanged` 64.01 → 7.19ms，`_buildRenderParts` 从每帧 789 次直接归零（换贴图不再重建整份部件）。Script Functions 总量 505.33 → 100.56ms，剩下的都在**区块工作线程**上：

| 热点 | 单帧耗时/调用数 | 说明 |
|------|----------------|------|
| `_applyBodyRect` | 16.17ms / 682 次 | R3.2 的 copy-on-write：复制指针数组 + 新建主体字典 |
| `_write_parts` | 11.00ms / 682 次 | 补丁仍重写该建筑**全部**实例行（Transform2D + 颜色 + 4 个 custom 浮点） |
| `getRenderParts` | 0.49ms / 1364 次 | 每个补丁建筑每帧被取两次：`_can_patch` 比大小一次、写缓冲一次 |
| `_can_patch` | 3.38ms / 100 次 | 100 个区块各一次 |
| `isRenderPartsDirty` | 2.13 + 1.76ms / 1124 次 | 事件通知列表里同一建筑反复出现 |

### 架构变更

- **parts 快照改在主线程下发**：`SWBuildLayer._refreshDirtyBuildChunks` 对每个脏建筑取一次 `getRenderParts()`，`patchMap[chunk]` 的元素由 `建筑` 变成 `[建筑, parts 快照]`；`_can_patch` 与 `calBuffer` 只读快照，不再从工作线程回调建筑组件。收益是三份的：省掉每建筑每帧一次的重复取用、把 copy-on-write 的分配挪回主线程、消除「主线程改字典 vs 工作线程读字典」的跨线程竞态。
- **style-only 快速通道**：`SWBuildCompoentRenderable` 记录最近一次快照是否只是主体 style 变了（`_lastSnapshotStyleOnly`，由 `_applyBodyRect` 置真、`_buildRenderParts` 置假）。若是，工作线程只把主体那几行的 **style 浮点**（`use_colors` 时实例行第 12 个 float，否则第 8 个）覆写为新值，引脚/底座行的 transform 与颜色沿用上帧缓冲。
- **为什么可以只写一个浮点**：`_can_patch` 已经校验 `_pingPongIndex == _rangesBufferIndex`（区间登记时的缓冲代次与当前一致），而这些实例行自上次整块重填以来只被同一个工作线程写过——除 style 外没有别的字节会变。掩码色变化只发生在放置/选中路径，那条路总是整块重填，会先把代次标记作废。
- 新增计数器 `SWMultiMeshInstance2D.s_patch_style_only_count`。

### 验收结果（GUT headless）

`test/render/test_r31_patch.gd` 增加一条断言：换贴图事件必须命中 style-only 快速通道（否则后面的逐浮点一致就只是整行重写的自证）。补丁产物与整块重填仍逐浮点一致。

| 用例 | 结果 |
|------|------|
| `test_circuit_led` + `test_ir_out_slots` + `test_r31_patch` | PASS：3 tests / 863 asserts / 2.5s |
| `ir_parity_test`（含 tick-batch 对拍） | PASS：8 tests / 879 asserts / 18.1s |
| `verilog_parity_test` | PASS：4 tests / 879 asserts / 2.8s |

### 剩余瓶颈（下一步）

- 每帧仍有 100 个区块各跑一次 `drawMap → 工作线程 → bufferCalFinish → multimesh.set_buffer()`，即使块内只有 7 个建筑变化，也要把整块 `PackedFloat32Array` 重新上传一次 GPU。方向：把 custom 通道（style/net/flags）拆成独立的局部上传，或让 `set_buffer` 只提交脏区间。
- 每个 chunk 实例各持有一个 `Thread`，视口内区块多时线程之间抢 CPU。方向：固定大小线程池 + 按 chunk 排队。
- 事件通知列表在 `_refreshDirtyBuildChunks` 里已按建筑去重（`changedBuilds` 字典），所以 `isRenderPartsDirty` 的 1124 次是真实的变化建筑数，省不掉；能做的是让每个建筑每帧的代价更低（见 R3.4）。

## 改造三·续三：R3.4 换贴图补丁零分配

### 动机

R3.3 把 parts 快照取用挪回主线程之后，`_applyBodyRect` 的 copy-on-write 也跟着上了主线程——每帧 682 次、16.17ms 自耗时（约占 120 帧预算的 1/5），而它只是把一个整数写进几个浮点位置。同时工作线程还残留 `pb.getRenderableCompoent()` 与 `comp.isSnapshotStyleOnly()` 两处跨线程回调。

### 架构变更

- **补丁条目自解释**：`[建筑, parts 快照, style 补丁]` 三元组，两者互斥。只换主体贴图时主线程只算一次 `get_style_id`，下发 `[style_id, bodyStart, bodyCount]`，**不复制 parts 数组、不新建部件字典**；结构变化才下发快照。工作线程不再触碰任何建筑组件。
- **缓存延迟纠正**：`getStylePatch()` 下发后置 `_bodyStylePending` 而不清 style 旧值；`getRenderParts()` 见到该标记才执行 `_applyBodyRect`。于是 copy-on-write 只在真正发生整块重填时付一次，且重填读到的永远是当前 `drawRect`。
- `_bodyRectDirty` 在补丁下发时即清除，同一建筑不会因“待补”状态每帧重复进脏列表；`markRenderPartsDirty()`（旋转/环路/重置）同时清两个标记，语义与 R3.3 一致。
- 新增退回原因 `style_patch_out_of_range`；删除 `isSnapshotStyleOnly()` 与 `_lastSnapshotStyleOnly`。

### 验收结果（GUT headless）

| 用例 | 结果 |
|------|------|
| `test_circuit_led` + `test_ir_out_slots` + `test_r31_patch` | PASS：3 tests / 863 asserts / 2.5s |
| `ir_parity_test`（含 tick-batch 对拍） | PASS：8 tests / 879 asserts / 17.4s |
| `verilog_parity_test` | PASS：4 tests / 879 asserts / 2.8s |

`test_r31_patch` 仍逐浮点比对「补丁产物 vs 整块重填产物」，因此延迟纠正路径（先下发 style 补丁、再整块重填）的正确性由该用例兜住。

## 改造四：R4.1 删掉电线 signal_state 的逐帧写回

### 动机（R3.4 之后的分析器数据，16 个 8 位计数器，实测 25 帧 / Process 106.89ms）

渲染侧已经不在榜上（`_applyBodyRect`、`_write_parts`、`getRenderParts` 全部消失），剩下的三大块都在主线程：

| 热点 | 耗时/调用数 | 说明 |
|------|------------|------|
| `SWCircuitControl.endTick` | 32.92ms / 1 | 其中 `_applyWireSignals` 26.57ms / 684、`_paintVisuals` 5.52ms |
| `SWBuildLayer._refreshDirtyBuildChunks` | 31.89ms / 1 | 其中 `isRenderPartsDirty` 9.50ms / 1379 |
| `SWCircuitControl.buildSignalChanged` | 33.18ms / 16 | IR 段求值 8.03ms、各类 `reCalSignals` ≈15ms |

`_applyWireSignals` 每拍把 684 个变化 net 的 `wireGroup.wireBuilds` 逐个 `setValue`，只为维护电线的 `signal_state` 字段。全工程 grep 确认：**没有任何逻辑读它**——求值读 `net.curSignal`，电线显示颜色由 `signalTex` 按 `net_id` 在 GPU 侧上色，剩下的读者只有存档和「建筑信息」调试面板。同理，`reCalSignals` 把输入 net 的全部电线建筑塞进通知列表，也只是为了让这条写回链跑到；这些电线在 `_refreshDirtyBuildChunks` 里必然被 `isRenderPartsDirty()` 挡掉（电线几何只随拓扑变化，拓扑变化由编辑路径标脏），1379 次检查里大半是空转。

### 架构变更

- 删除 `_applyWireSignals` / `_queueNetVisual` / `_tickNetSignals`：拍尾只剩 signalTex 上色。顺带消掉 T2.8 为「电线末位写回者胜」引入的写入次序约束——不再有共享字段要按触碰顺序定胜负。
- `_pushDirtyNets` 只对多驱（wired-AND 争议）net 做 slot 回溯写回；单驱 net 的 `curSignal` 已由本次 OP_OUT 写好，无需二次解析。
- **显示电平改为现取**：`SWBuildItemDefine.getDisplaySignal()` 对电线走 `SWBuildCompoentCircuit.getWireLevel()`（电线返回 `net.curSignal`，交叉电线固定取 `v_net`，基类返回 -1 表示回落到 `signal_state`）。存档与调试面板都改用它；树模型（`useIR=false`）里 gate `getValue` 仍会写电线 `signal_state`，但那不再是任何显示口径的来源。
- `SWBuildCompoentCircuit.reCalSignals()` 只返回 `[buildRef]`，不再展开 `net.wireGroup.wireBuilds`。
- 对拍快照的 B token 由 `signal_state` 改为 `getDisplaySignal()`，`circuit_test_harness.get_signal_state()` 同步——电线电平改由 net 派生后，两轮比较的仍是同一份功能真相。

### 验收结果（GUT headless）

| 用例 | 结果 |
|------|------|
| `test_circuit_led` + `test_ir_out_slots` + `test_r31_patch` | PASS：3 tests / 863 asserts / 2.5s |
| `ir_parity_test`（含树 vs IR、tick-batch 对拍） | PASS：8 tests / 879 asserts / 18.5s |
| `verilog_parity_test` | PASS：4 tests / 879 asserts / 2.9s |

### 剩余瓶颈（下一步）

- `buildSignalChanged` 里 `reCalSignals` 仍占 ≈15ms：IR 模式下 LED/寄存器/非门的 `reCalSignals` 其实只需要「读 slot → 换贴图」，不该再走一遍求值入口。
- `_refreshDirtyBuildChunks` 每个脏建筑新建 3 个临时数组作为补丁条目（每帧约 2700 次分配）。方向：按 chunk 下发扁平的 `PackedInt32Array` 行描述（主线程查 `_instRanges` 需先把它变成主线程可见的发布副本）。
- 每帧 129 个区块各跑一次 `set_buffer` 整块上传；每个 chunk 实例各持有一个 `Thread`。



## 改造五：Phase 2 变更定向求值（use 表 + 拓扑序工作列表）

### 动机（R4.1 之后的分析器数据，16 个 8 位计数器，实测 95 帧 / Process 47.52ms）

电线写回链删掉之后，榜首整段回到事件路径：

| 热点 | 耗时/调用数 | 说明 |
|------|------------|------|
| `SWCircuitControl.buildSignalChanged` | 27.12ms / 16 | 每次时钟事件一条 |
| └ `evaluate_range`（整段重跑） | 8.05ms / 16 | 16 个计数器 = 16 次全段扫描 |
| └ 各类 `reCalSignals` | ≈5.6ms | Pass A BFS 展开的下游规模 |
| `_paintNet` | 2.21ms / 2652 | signalTex 上色，已按需 |

语义问题：一个时钟脉冲只驱动它所在的电路段，而 IR 路径每个事件都把**整段指令重跑一遍**，再用 Pass A 的 `noticeMap` BFS 找出「可能受影响的下游建筑」逐个 `reCalSignals`。事件的真实影响面（计数器里是一个寄存器到 LED 的一小片逻辑）与工作量（整段几百条指令）完全脱钩。

### 架构变更

- **三张索引表**（`SWBoolProgram.build_indices()`，编译器 `compile()` 末尾一次性建立，幂等可重建）：
  - `slot_uses[slot] → Array[指令下标]`（升序）：谁消费这个 slot；
  - `leaf_insts[build.id] → Array[指令下标]`：该建筑的 `OP_READ`/`OP_LATCH` 状态驱动叶，即事件种子；
  - `_net_input_insts[net] → Array[指令下标]`：谁 `OP_INPUT` 读这个 net。
- **变化定向传播**：`evaluate_from(seeds)` 用小顶堆按指令下标弹出。弹出序 = 编译器拓扑发射序 ⇒ 任一指令求值时其输入已定值，**一次事件内每条指令至多执行一次**（无需迭代、无需 visited 集合）。只有 `dst` 值真的变了才 `_propagate`，`OP_OUT` 只在 `net.curSignal` 真变化时才把下游 `OP_INPUT` 入队——变化在第一个不翻转的门处自然停止。
- **`_eval_inst(i, propagate)` 抽出共用**：整段路径 `_evaluate_span` 按线性扫 propagate=false，变更定向 propagate=true，两条路径求值语义同源，不存在第二份实现。
- **`useChangeDirected` 单开关回退**（默认 true）：`buildSignalChanged` 头部走快路径（跳过 Pass A BFS），关掉即完全回到「整段重跑 + BFS」旧路径；旧路径与 `useIR=false` 树路径都仍在对拍覆盖内。
- **安全阀**：`_cyclic_inst` 标记 `iters>1`（Kosaraju 检出组合环）段内的指令，一旦传播碰到就 `_hit_cyclic` → 清空堆退回全量 `evaluate()`；另有 `op_arr.size()+seeds` 的弹出预算兜底。种子为空同样退回旧路径。
- **`_pending_nets`**：`_applyNetDriver` 在 IR 之外改写 `net.curSignal`（wired-AND 末位胜）后登记，下一个事件的种子会补读这些 net 的 `OP_INPUT`——这是整段重跑免费送掉、变更定向必须显式补的依赖。

### 验收结果（GUT headless）

| 用例 | 结果 |
|------|------|
| `test_circuit_led` + `test_ir_out_slots` + `test_r31_patch` | PASS：3 tests / 863 asserts / 2.6s |
| `ir_parity_test`（新增 CD 对拍 + 指令数断言） | PASS：10 tests / 887 asserts / 33s |
| `verilog_parity_test` | PASS：4 tests / 879 asserts / 3.0s |

- `test_parity_change_directed_matches_full_segment`：计数器2、加法器3 两份存档，24 拍时钟 + 开关事件，`useChangeDirected` 开/关逐拍对比「全部建筑显示电平 + 全部 net curSignal + 寄存器 qState」，零差异。
- `test_change_directed_evaluates_fewer_instructions`（计数器2，8 轮 × 16 个时钟事件取平均）：

| 口径 | 整段重跑 + Pass A BFS | 变更定向 | 比值 |
|------|---------------------|---------|------|
| 每次事件执行指令数 | 499.0 | 3.0 | **省 99.4%** |
| 每次事件墙钟耗时 | 1.714ms | 0.110ms | **15.6×** |

  断言口径为 `cd/full < 0.6`（实际比值 0.006），耗时只打印不断言以免把机器噪声写进验收门。

### 剩余瓶颈（下一步）

- 指令数已降到 O(影响面)，但 GDScript 解释器仍是乘数：`_eval_inst` 的 `match` + 数组下标每次约 10 层解释开销。Phase 4 把求值循环搬到 GDExtension（C++）后，同样 72 条指令的绝对耗时还应再降一个数量级。
- `reCalSignals` 的 LED/寄存器/非门 ≈5.6ms 未动（任务 #3）。
- 每帧 129 区块 `set_buffer` 整块上传、每 chunk 一个 `Thread`、补丁条目 3 个临时数组。

## 改造六：Phase 4 求值循环搬进 GDExtension（SWBoolEval）

### 动机

Phase 2 把每次事件的指令数降到 O(影响面)，但乘数仍是 GDScript 解释器：`_eval_inst` 的 `match` + `PackedInt32Array` 下标 + `Dictionary` .has/erase，一条指令约十层解释。事件路径拆解（改造五「剩余瓶颈」）显示求值本体只占 17%，可是**退回整段收敛的最坏情况**（组合环段、种子为空、百万表达式）仍然与指令总数成正比，这一项必须换成原生。

### 架构变更

- **职责切分**：GDScript 保留编译器、段元数据、种子选择与 `SWNet`/`SWBuildItemDefine` 对象桥接；C++ 持有指令数组、slot 位图、net 电平表与两张 CSR use 列表（`slot → 消费指令`、`net → OP_INPUT 指令`）。原生侧是求值状态的**唯一 owner**，GDScript 的 `_slots` 降级为每事件按变化槽回写的镜像——重编译 `load_slots` 与「关开关回退 GDScript」都依赖它，因此镜像必须在 `_native_apply_changes()` 里同步。
- **零清理工作列表**：堆元素带代际戳（`heap_stamp[i] == heap_stamp_id` 即在堆中），每事件只自增戳记，省掉 GDScript 版 `_in_heap.clear()` 的哈希表重建；`heap_stamp_id` 触顶时整表归零重来。
- **叶子回读**：`OP_READ`/`OP_LATCH` 通过 `set_leaf_callable` 注册的 `SWBoolProgram._native_leaf_cb` 反向调用组件 `getPinReadState`，与 GDScript 路径同源，状态机真相仍在组件里。
- **net 值一致性**：原生 `OP_INPUT` 读自己的 `net_values`，不再看 `net.curSignal`。IR 之内只有 `OP_OUT` 写 net（原生自己维护）；IR 之外只有 `_applyNetDriver`（wired-AND 末位胜）会写，它已 `mark_net_dirty` 登记，`collect_seeds()` 在清空 `_pending_nets` 前把这些 net 的现值 `sync_net` 推进原生侧。
- **变化上报**：`get_changed_slots` / `get_changed_net_ids` / `get_changed_net_values` 三个 `PackedInt32Array` 回灌 `changed_slots` / `dirty_nets`，事件路径的 `_collect_changed_builds` + `_pushDirtyNets` + 上色逻辑一行未改。
- **`useNativeEval` 单开关回退**（默认 true，`SWCircuitControl` → `SWBoolProgram.set_native_eval()`）：`ClassDB.class_exists("SWBoolEval")` 失败（未编译扩展、release 模板缺 `.windows.release` 库）时置 `_native_failed`，`_native` 保持 null，全部入口自动走 GDScript；`get_slot_value` / `evaluate` / `evaluate_range` / `evaluate_from` / `begin_event` / `collect_seeds` 六个入口是唯一分派点。
- **工具链**：godot-cpp 需按本机引擎重新生成绑定（4.7.2 API dump），并修掉两处上游问题——`global_constants.hpp` 把 `<cstdint>` 的 `INT*_MIN/MAX` 当全局常量发射（既不能声明、`#undef` 又会污染后续 STL 头，生成代码对这批名字零引用，直接跳过）与 `INT64_MIN` 字面量 MSVC 不合法。构建：`cmake -S gdextension -B ../build/sw_circuit_native -G "Visual Studio 17 2022" -A x64` → `cmake --build ../build/sw_circuit_native --config Debug`（build 目录放在仓库外，多配置生成器会往里塞几百个 .obj），产物按 `.gdextension` 声明落到 `gdextension/bin/`。必须 `--config Release`：预编译的 godot-cpp 静态库虽然是 `template_debug` 名字，CRT 却是 `/MD`＋`_ITERATOR_DEBUG_LEVEL=0`（名字里的 debug 指 Godot 的 `DEBUG_ENABLED`，与 CRT 无关）；用 Debug 配置链接会报 78 个 LNK1319/RuntimeLibrary 不匹配，而且**失败链接会把 `bin/` 里已有的 dll 删掉**——本项目求值入口是「拿不到原生类就回落 GDScript」，dll 没了测试照样全绿，只是悄悄失去加速。为此 CMakeLists 把 `MSVC_RUNTIME_LIBRARY` 固定成 `MultiThreadedDLL`，对拍用例也各自断言 `_native != null`。

### 验收结果（GUT headless）

| 用例 | 结果 |
|------|------|
| `test_circuit_led` + `test_ir_out_slots` + `test_r31_patch` | PASS：3 tests / 863 asserts |
| `ir_parity_test` + `verilog_parity_test`（新增 2e 原生对拍 + 组合环趟数对拍） | PASS：5 scripts / 13 tests / 939 asserts / 57s |
| 仅 `verilog_parity_test` | PASS：4 tests / 879 asserts / 2.8s |

- `test_parity_native_matches_gdscript_eval`：计数器2、加法器3 各跑「GDScript 变更定向 vs 原生变更定向」+「GDScript 整段 vs 原生整段」（覆盖 `evaluate_all`/`evaluate_span`），逐拍对比全部建筑显示电平 + 全部 net curSignal + 寄存器 qState，零差异。
- `test_native_matches_gdscript_on_cyclic_span`：两份存档的段全是 `iters=1`（探针跑过：加法器3 1/1 段、计数器2 1/1 段都是 iters=1），存档对拍根本走不到 `iters>1` 的多趟不动点分支，故手工搭一条「三格反相环」段（每趟都在翻转、永不收敛），对 `iters=1/2/5/6` 逐一比 收敛值 / 执行指令数 / 变化槽集合。指令数必须相等，否则两侧趟数口径不同——这条断言逼出了实现修正：GDScript 的 `prev` 初值是空数组，第一趟比较恒为假，所以 `iters>1` 至少跑两趟，原生侧原来「先快照再求值」会少跑一趟，已改成同款循环。
- `test_change_directed_evaluates_fewer_instructions`（计数器2，每行 24 轮 × 16 个时钟事件 = 384 次事件取平均；轮数从 8 提到 24 是因为 8 轮下「整条事件」列的会话启动/warm-up 噪声能盖住真实差异）：

| 口径 | 每次事件指令 | 求值本体 | 整条事件 |
|------|------------|---------|---------|
| 树 pull | 0 | — | 16.137ms |
| IR 整段重跑 | 499.0 | 0.8484ms | 1.9105ms |
| IR 整段 + 原生 | 499.0 | **0.0663ms**（12.8×） | 1.1084ms |
| IR 变更定向 | 3.0 | 0.0275ms | 0.2675ms |
| IR 变更定向 + 原生 | 3.0 | **0.0078ms**（3.5×） | 0.1982ms |

  Phase 2 + Phase 4 叠起来，一次时钟事件 1.91ms → 0.198ms（**9.6×**）。CD 路径只剩 3 条指令，原生能省的绝对量已到微秒级（省 0.02ms），瓶颈转移到事件外围 glue；而「整段重跑」这条最坏路径（组合环退回、百万表达式整段收敛）的求值本体被压到 1/12.8，正是百万表达式场景要的量级。
  **订正**：本表的 3.0 条/事件是修复前的测量，「便宜」正是因为变更定向路径压根没把寄存器叶指令踢进队列——同一口径在改造七修复后为 11.0 条/事件，计数器才会真的走动。
  同口径在改造五里量到「整段 1.714ms / 变更定向 0.110ms」，与本轮的 1.91/0.267 有 ±2× 的绝对差（headless 下 GDScript 解释耗时受机器负载影响明显），所以跨章节只比同一次运行内的比值，不比绝对毫秒。
  断言口径：`nat.insts == cd.insts`（指令数必须与 GDScript 完全一致）与 `full_nat.eval_ms < full.eval_ms`（只对可稳定复现的整段路径断言，微秒级的 CD 差值不进验收门）。

### 剩余瓶颈（下一步）

- 变更定向 + 原生之后，求值只占整条事件的 3.7%；`reCalSignals`（任务 #3）与 `_collect_changed_builds`、`_pushDirtyNets`、上色才是事件路径的大头，其中 `reCalSignals` 在 IR 模式下仍是「树语义重算」，应改成「读 slot + 换贴图」薄路径。
- 每帧渲染侧未动：129 区块 `set_buffer` 整块上传、每 chunk 一个 `Thread`、补丁条目 3 个临时数组。
- 目前只发 `windows.debug` 库；导出 release 模板前需补 `.windows.release.x86_64` 配置，否则运行期自动回落 GDScript（功能正确，只是失去加速）。

---

## 改造七：计数器冻结与删除闪退回归修复

用户实测「两个 8 位计数器不跳了，删除建筑会闪退」。两条独立根因，都不在渲染侧。

### 根因与修复

- **计数器冻结**：寄存器的 Q 是状态驱动的 `OP_READ` 叶指令，`qState` 只在 IR 之外由 `reCalSignals()`（Pass B）改写；叶指令没有操作数，use 表无从把它踢进工作队列，于是时钟事件锁存完之后新的 `qState` 永远传不下去，变更定向路径每拍只求值 3 条指令便收手（就是上面被订正的那个数）。修复：编译期把每段内时序元件的叶指令登记进 `seq_leaf_insts[circuitID]`，`collect_seeds()` 在事件种子后追加**源所在段**的时序叶。播种范围限制在源所在段而非全局所有寄存器，与整段重跑路径「每事件重读本段全部叶」逐拍等价，代价仍是 O(依赖锥 + 本段寄存器数)，跨电路不会互相打拍。
- **删除建筑的两处漏账**：`_do_cut()` / `_do_delete_selected()` 没照 `onEraseDragEnded()` 的口径收尾——既不调 `updateBuildCircuit()` 重建电路，也不把被删时钟从 `clockBuildArr` 注销，于是已删除的时钟继续逐拍驱动旧电路。补上注销后立刻暴露出第二个更深的崩溃：重编译会让指令数组变短，而原生侧 `configure()` 用 `Vector::resize_zeroed()` 复位 CSR——它等价于 `CowData::resize<true>`，**只清零新增尾部**，长度不变或缩小的那部分保留上一轮的桶计数，前缀和偏大，`use_items` 写入下界越出（`FATAL: Index p_index = 1702 is out of bounds (size = 1656)`）。修复：改用 `resize_clear()`（`resize` + 全表写 `T()`），`slot_count`/`net_count` 一律从指令流重新取上界而不是信调用方传进来的旧值，`_native_setup()` 的口径取 `_slots` 镜像长度（镜像跨批次只增不减，两侧必须同源）。`slots` 仍只扩容不清零，槽值要活过重新 `configure`。
- 叶子回读加了失效守卫：失活段的 meta 仍留在表里，`_leaf_state()` 逐层校验 `is_instance_valid(build)` 与组件非空后回 0；GDScript 路径与原生回调统一走 `_leaf_state_of(slot)` 读同一份 `dst → [build, dir]` 镜像，避免两条路径取到不同形状（此前 `_eval_inst` 直接把 `latch_meta`/`read_meta` 的 Dictionary 传给形参为 `Array` 的函数，刷出满屏 SCRIPT ERROR）。

### 新增回归用例（并入默认门禁）

- `test_runtime_tick.gd`：不注入事件，让游戏自己的 `_process` 时钟循环跑 12 组采样，GDScript 变更定向 / 原生变更定向 / 原生整段 / 旧树四条路径都必须「位串至少变过两次」。先把存档里的开关全拨亮——开关全灭时加数为 0，`Q+0=Q` 保持 0 是正确行为，静止轨迹什么也证明不了。
- `test_delete_regression.gd`：走真实删除入口 `_do_delete_selected()`，删时钟与删寄存器各跑变更定向/整段两种模式，断言建筑表已摘除、时钟数 -1，删除后再空转 180 帧存活且存活那路计数器继续跳。
- `ir_parity_test.gd` 新增 `test_parity_counting_counter_matches`：`2x计数器` 开关全亮下跑 24 拍，变更定向 vs 整段 vs 原生三方逐拍对拍（LED/net/qState），并断言时钟打拍期间状态确实在变。

### 验收结果（GUT headless）

| 用例 | 结果 |
|------|------|
| 默认门禁（`test_*.gd`，新增两份回归后） | PASS：5 scripts / 11 tests / 881 asserts / 27.1s |
| `ir_parity_test`（含新增计数器对拍） | PASS：6 scripts / 21 tests / 948 asserts / 138.9s |
| 仅 `verilog_parity_test` | PASS：4 tests / 879 asserts / 4.2s |

修复后同口径重测 `test_change_directed_evaluates_fewer_instructions`（计数器2，24 轮 × 16 时钟事件）：

| 口径 | 每次事件指令 | 求值本体 | 整条事件 |
|------|------------|---------|---------|
| 树 pull | 0 | — | 12.142ms |
| IR 整段重跑 | 499.0 | 0.7203ms | 1.5951ms |
| IR 整段 + 原生 | 499.0 | **0.0545ms**（13.2×） | 0.8974ms |
| IR 变更定向 | 11.0 | 0.0526ms | 0.1982ms |
| IR 变更定向 + 原生 | 11.0 | **0.0300ms**（1.8×） | 0.1733ms |

变更定向从 3 条（不算）涨到 11 条（真在数）后仍是整段重跑的 1/45，整条事件耗时几乎没变（0.198 → 0.173ms，本轮量测噪声内）；比值口径下整段 + 原生仍有 13.2×。

---

## 改造八：存档带上元件状态

用户报「加载存档后开关全灭、计数器回到起点」。存档其实写了每个建筑的 `signal_state`，但那只是**显示快照**：求值入口读的是元件自持状态，加载时没人把它们写回去，于是首趟求值就把快照覆盖成默认电平。

- 新增 `SWBuildItemDefine.getStateData()` / `restoreStateData(data)` 一对虚函数，存进 `builds[].state` 字段；组合元件（门/电线/灯泡）无自持状态，回空字典即可。
- 三个有状态的元件各自实现：开关/按钮存 `pressed`；时钟存 `curSig`（相位不存，加载后第一拍整拍错开）；1bit 寄存器存 `qState` + `lastClk/curClk/curD`——只存 `qState` 不够，沿检测历史一丢，加载后第一次采样要么漏沿要么误锁存。
- 恢复点必须落在 `addBuild`/`updateBuildCircuit` **之前**：首趟求值就要读到恢复后的状态。
- 版本仍为 `SAVE_VERSION = 1`，`state` 字段缺失即按默认值走，老存档照旧能读（只是仍然回到起点）。

### 顺带修掉的显示滞后

`updateBuildCircuit` 里那次全量 `reCalSignals`（`createCircuit` 内）跑在 **IR 编译之前**：加载时程序已被 `resetIR` 清空，它走的是树路径，编译后的 slot 算出来没人再刷显示，于是 LED/门的显示比逻辑滞后一次重算。探针实测：存前活体 `led=…101100001…`，同状态重算并补一次 Pass B 后变成 `…110111110…`，20/80 位对不上。修复是在 `boolProgram.evaluate()` + `_pushDriverNets` 之后，对受影响的非时序元件补一次 `reCalSignals`（时序元件排除：多跑一次会重复消费在路上的那个上升沿）。这条 Pass B 与 `qState` 无关，实测对拍用例的指令数口径不变。

### 验收结果（GUT headless）

| 用例 | 结果 |
|------|------|
| 默认门禁（新增 `test_save_state`） | PASS：6 scripts / 12 tests / 891 asserts / 39.9s |
| `ir_parity_test` | PASS：7 scripts / 22 tests / 958 asserts / 167.4s |
| `verilog_parity_test` | PASS：7 scripts / 13 tests / 907 asserts / 41.7s |

`test_save_state` 把快照取在「结算过在路上的上升沿」的不动点（先跑一次与加载路径同款的 `updateBuildCircuit`），否则存前是未结算态、载后是已结算态，凭空差半拍。断言四份状态串（开关/时钟/寄存器/LED）按建筑 id 归一后逐位相等，并要求载后继续打拍仍能让 `qState` 前进——「显示对了但状态机断了」也要能抓住。

---

## 改造九：存档加载路径提速（复用按轮邻接表 + 定义资源缓存）

用户报「加载存档非常慢」。先确认不是改造八带回的：40896 建筑的存档里，本轮新增的状态恢复与补绘只占 ~30ms，8.2s 是**改造前就存在**的全量重建成本，且随建筑数线性增长。

### 三项改动

- **电线组邻接表复用**（`getWireGroupBuilds`）：BFS 每根电线都重做一遍四方向空间查询，而同一求值轮里 `find1` 已经查过；改走 `SWCircuitControl.current.getNeighborsCached()`，`control == null` 时回落原路径。
- **`resetEmptyWireNet` 复用同一份缓存**：电线四向都是端口，缓存的邻接表方向集合与「逐方向查邻格 + 判断对方端口」等价，改成位掩码判定（零分配）。
- **`SWBuildCompoentCircuitWire.getNet` 复用邻接表**：净网阶段同样逐方向查网格，改为遍历缓存邻接表；原循环 `range(3,-1,-1)` 与 `getBuildIOConnectBuildArr` 的收表顺序一致，遍历顺序逐位相同。
- **建筑定义资源按名缓存**（`SWBuildLayer.load_save_data`）：同一种建筑反复 `load("res://xxx.tres")`，40k 建筑省下几万次路径拼接与资源查找。

### 行为中立证明

`tools/repro_load_save.gd` 加了快照：加载后按建筑 id 归一，逐建筑记 `id:getDisplaySignal():in_loop`。

| 对比 | 结果 |
|------|------|
| 改动前 vs 改动后（16x计数器 + 计数器2 + 加法器，共 44471 建筑） | 463705 字节逐字节相同（`cmp` IDENTICAL） |
| 再加 `getNet` 复用后 | 仍逐字节相同 |
| 最终态 vs 基线（3 个存档） | 前 463705 字节相同，仅多出本次追加的 `38译码器` 一段 |

### 实测（headless，`load_save_data` 整段）

| 存档 | 建筑数 | 改动前 | 改动后 | 省下 |
|------|--------|--------|--------|------|
| 16x计数器 | 40896 | 8390ms | 5911 / 5996ms | −29% |
| 4x计数器 | 10224 | — | 1447ms | — |
| 计数器2 | 2556 | 715ms | 422ms | −41% |
| 加法器 | 1019 | 494ms | 188ms | −62% |
| 38译码器 | 434 | — | 101ms | — |

探针口径（`updateBuildCircuit` 内部，40896 建筑）：`find1=1314 clearState=728 nets+ids=608 resetEmptyWire=140 getCircuit=163 split+createCircuit=517 dedupe=40 loops=100 compile=199 evaluate=4 push=83 repaint=30`，合计 3956ms；改动前 `nets+ids` 是 1164ms。建壳+恢复 1869ms、刷块 142ms。

> 探针本身不是零成本：headless 下每条 `print` 走 Windows 管道实测 50~100ms，`load_save_data` 里两条就吃掉 ~200ms——小存档的绝对值要等探针摘掉后再看（上表已是摘除后的数）。

### 窗口态（真实渲染）

`16x计数器`：同步加载 5207ms，紧接着**第 1 帧 2891ms**（视口 9 个区块任务一次做完，约 320ms/区块），之后稳态 16~18ms/帧。用户感知的冻结 ≈ 5.2s + 2.9s。

### 放弃的路子：加载走「冷启动」快路径

`updateBuildCircuit` 在加载场景下 `find1` 是纯浪费（输入已经是全量建筑），跳过它能再省 1.3s。实测对拍失败：`冷==全=false`，计数器2 里 12/2556 个建筑的显示电平不同（寄存器 0 个差异），差异集中在挂在 LED 输入端、没有驱动源的悬空电线上。根因不是逻辑分歧而是**顺序**：`find1` 把结果重排成字典插入序，而悬空 net 的最终电平取决于求值顺序。已回退，留下一个语义问题待定：无驱动源的电线该显示什么。

### 验收结果（GUT headless，改动后）

| 用例 | 结果 |
|------|------|
| 默认门禁 | PASS：6 scripts / 12 tests / 891 asserts / 32.2s |
| `ir_parity_test` + `verilog_parity_test` | PASS：23 tests / 974 asserts / 132.6s |

### 剩余开销排序（16x计数器）

1. 视口首帧区块几何重建 2.9s（与正常平移同一条路径，密集建筑下单区块 ~320ms）
2. `find1` 1.3s（加载场景可省，但要先解决悬空 net 的顺序语义）
3. 建壳+恢复 1.87s（每建筑 ~45µs：`CreateCompoent` 无池化，建筑 + 状态 + 组件各一次 `new()`）
4. `clearState` 728ms、`split+createCircuit` 517ms

## 改造十：P0 机器人/物品场景高频重构基线（只测量，不改语义）

> 总纲见 `docs/高频电路驱动物品重构计划.md`。本系列（改造十起）聚焦**机器人/物品场景**：内部电路高频驱动可移动物品、玩家感知不到，自治电路达 100MHz 等效。每阶段按「改动→单测→改老测试→变异验证→文档存档→验收」推进。

### 动机

88 台 IO 每拍 ~5147µs（≈132Hz），纯求值仅 ~12µs，**99% 是 GDScript 逐台记账**。后续 P1–P6 需要一个可一键重跑的基准做对照，先把当前数字钉死入档。

### 架构变更

- 新增单文件 GUT 运行器 `test/run_single.gd` + `test/run_single.tscn`：只 `add_script` 命令行指定的那一个文件（**绝不 `add_directory`**，用户明令禁止跑全部测试），结果写 `res://_tmp_gut_result.txt`（headless stdout 常拿不到），跑完即退出。用法：`Godot --headless --path <proj> res://test/run_single.tscn -- res://test/circuit/test_xxx.gd`。
- 新增基线用例 `test/circuit/test_perf_baseline.gd`：1 台 MCU + 88 台 LED 同绑 `led.swcir`（进同一位平面组），驱动 IO 相位序列（`_step_io_ents`/`_step_dir_links`/`_flush_io_dirty` 高低各一遍），批量开/关各测 200 拍（预热 20），分段计时入档 `res://_tmp_perf_baseline.txt`。**耗时只打印/入档、不断言具体数值**（机器噪声不进验收门），只断言「确实跑出了拍」。

### 验收结果（headless，N_LEDS=88，WARMUP=20，MEASURE=200）

| 路径 | 每拍 | 等效 Hz | io_high | dir_high | flush_high | io_low | dir_low | flush_low |
|------|------|---------|---------|----------|------------|--------|---------|-----------|
| batch=true | 5747µs | 174.0 | 1712 | 1399 | 396 | 327 | 1477 | 427 |
| batch=false | 10673µs | 93.7 | 2531 | 2273 | 1026 | 1532 | 2262 | 1028 |

（分段单位 µs/拍）GUT 4/4 PASS。合成基准与真实存档场景（b70：5147µs/132Hz）量级一致；差异来自真实场景另有机器人动作/检测开销与不同布局。

### 剩余瓶颈（基线定位，指导 P1–P6）

1. **方向链** `dir_high+dir_low ≈ 2876µs/拍`（批量下占 ~50%）→ P3 事件化 / P4 记账下沉的首要目标。
2. **io_high 1712µs/拍** → P4 IO 原生 glue（对标机器人组已有的 `SWBitBatchGlue`）。
3. 纯求值 ~12µs/拍，**求值不是瓶颈**；自治段快进（P1/P2）针对的是「拍数」而非单拍成本。

## 改造十一：P2 位平面组级快进引擎（SWGroupFastForward）

### 动机

P0 定位瓶颈是「拍数 × 逐台记账」，不是单拍求值。要让自治电路达 100MHz 等效，必须能在一帧里把整组寄存器一次性前进 K 拍（K 可达 10⁶），而不是逐拍跑 K 遍位平面。用户已有 `SWFastForward`（单份表达式程序的下一状态函数 f(s)，四级：闭式/仿射矩阵幂/转移表+环/逐拍），本阶段把它**组合**到 IO 位平面组上：一份转移表/闭式服务整组所有台。

### 架构变更

- 新文件 `circuit/sim/sw_group_fast_forward.gd`（`class_name SWGroupFastForward`）：
  - `prepare(g, fixed_per_sub=[]) -> bool`：每子电路建一个 `SWFastForward`（`preload` 只读组合，不改其源码逻辑）。拒绝条件（返回 false 回退逐拍，绝不静默算错）：开关关/组空；任一子电路 `_cascade`（纹波：寄存器 clk 依赖别的 Q）；`bb.expr==null`；非时钟源各台不一致；`ff.setup` 失败；`ff.tier==4`；`ff.k != reg_count`。
  - `advance(n) -> bool`：每子电路每 bit 读 k 位 s0 → `ff.state_after(s0,n)` → 写回 `reg_q`；`reg_clk` 清 0（末相位低）、`reg_valid=-1`（已对齐）、clk 源写 0；最后整组 `group.tick()` 一次（clk=0 无上升沿，只刷新组合输出 + 走 `_loop` 收敛，与逐拍参考末低相位同口径）。
  - `_frozen_sources`：跳过 `lock_clk_slot`（每拍翻）**与 `lock_q_slot`（Q 是状态不是冻结输入，各台初态本就不同）**，校验其余外部源各台一致。
- **关键决策**：只拒 `_cascade`（纹波），不拒 `_has_loop`。寄存器自反馈（D=NOT Q 计数器）令 `_has_loop=true`，但被锁存切开、f(s) 可建模；拒它会把所有计数器误杀。真·门级组合环不在本期范围，由对拍兜底。
- **修复用户自有文件 `circuit/sim/sw_fast_forward.gd` 的一处真实 bug（已征得重构目标授权，特此明示）**：`_set_tail` 原 `t3_pos[t]=0`，改为 `t3_pos[t]=t3_pos[nxt]`。原写法让 Tier3「尾+环」分解里**尾状态**走 mu 步入环后从环首而非真实入口起算，`state_after(尾态,N)` 错拍（例：sync2 电路 init 态 2 跳 37 拍应得 1，旧码得 0）。纯环（mu=0）与 Tier1/2 不受影响。此 bug 同样影响逻辑场景 `run_ticks` 的快进路径，修复一并受益。

### 验收结果

- 新单测 `test/circuit/test_group_fast_forward.gd`（NB=9 跨两字、K=37）：toggle（Tier1 counter）/sync2（Tier3 含尾态）逐位对拍零差异、百万拍闭式 `(init+K)&1`、纹波拒绝、开关回退。**5/5 PASS，23 断言**。
- **变异验证**：把 `advance` 的 `state_after(s0,n)` 改成 `s0`（不前进）→ toggle/sync2 对拍立即失败（2/5），证明用例钉死正确性。
- 回归：`test_fast_forward.gd` 7/7（43 断言，含 Tier3 环跳转对拍）修复后仍全绿；`test_io_batch_parity.gd` 3/3（8 断言）不受影响。
- 测试网表教训：`_compute_needs_cascade` 直接拿 `dev_clk_net`（net ID）当 net 下标走驱动图，真实 .swcir 的 net_id==下标（0 基连续）；测试网表必须用 0 基连续 net ID，否则 clk 源被误判成纹波。
- 引擎暂态教训：位平面首拍上升沿采「求值前的 D 缓冲」（种子态全 0），有一次性启动暂态；真实实体连续运行早已求值过。对拍用例在 `_make_group` 末尾先 clk=0 预热一拍，让参考与快进都从稳态起跑。

### 剩余瓶颈 / 下一步

- 引擎已就绪但**尚未接进机器人节拍器**（P1）：当前 `SWRobotTick` 仍逐半拍 GDScript 循环。P1 将在输入冻结 + 纯同步的自治段用 `advance(K)` 替代 K 个半拍，虚拟 `beat_count += K`，物品层帧末读一次最终输出。
- 纹波/数据当时钟电路仍走逐拍（P4 原生位平面承接）。

## 改造十二：P1 自治段快进接线（try_fast_forward_io + SWRobotTick）

### 动机

P2 引擎能整组跳 K 拍，但机器人节拍器 `SWRobotTick` 仍逐半拍 GDScript 循环。P1 把引擎接进节拍器：自治段一帧里用一次 `advance(K)` 替代 K 个半拍，虚拟 `beat_count += K`，物品层只在帧末读一次最终输出——这就是「内部 100MHz、玩家只看到 60Hz 表现」的落点。

### 架构变更

- `scene/entity/sw_entity_layer_system.gd`：
  - 新增 `io_fast_forward_enabled=false`（**默认关，灰度**）、`io_ff_min_beats=64`、`perf_ff_beats`、`const IO_FF=preload(sw_group_fast_forward.gd)`。
  - 新增 `try_fast_forward_io(n_beats) -> bool`：满足全部安全前提才整组 `advance(K)` 并刷新一次颜色/data_out，返回 true；否则返回 false 回退逐拍。每次现 `prepare`（不跨帧缓存，输入可能随玩家操作变，靠 K≥64 摊薄）。
- `scene/sw_robot_tick.gd`：`_physics_process` 在逐半拍循环前尝试 `try_fast_forward_io(n_half/2)`；成功则 `beat_count += K`、奇数半拍补一个上升沿、发末相位、批末 flush，直接 return；失败原样走逐拍循环。`actual_hz` 仍按 `n_half*0.5` 计（含虚拟拍）。

### 安全边界（任一不满足即回退，绝不静默算错）

开关开 + K≥64；**无机器人逐拍动作**（`_entities` 里非 IO 且绑电路的台存在则拒）；**无方向链**（`_dir_ents` 非空拒）；**LED 无左邻 data_out 耦合**（有左邻拒）；全部 IO 走批量；每组 `prepare` 通过（纯同步、输入冻结、非纹波）。

### 关键结论（诚实上限）

**耦合链不在本路径范围**：用户主场景 MCU→LED 每拍输入在变（方向链/led_in），单组「输入冻结」前提不成立，`prepare`/左邻检查会拒绝 → 回退逐拍。要让耦合链也达虚拟 100MHz，需把整条链组合成一份大状态机再快进（**P2 扩展：组合链快进**，待做）。本阶段先覆盖真正自治的电路（独立计数器/序列发生器），并保证默认关时行为与改造前完全一致。耦合场景的实际提速由 P3 事件化 + P4 原生 glue 承接。

### 验收结果

- 新单测 `test/circuit/test_io_fast_forward.gd`（合成翻转寄存器 backing 真实 LED 实体，走真实实体层，不依赖 user://saves）：自治对拍（跳 100 拍==逐拍 100 拍，寄存器+灯色逐位一致）、百万拍闭式 `(init+K)&1`、默认关回退、邻接耦合回退、拍数不足回退、**SWRobotTick 接线**（一帧 400 半拍→快进 200 整拍，虚拟 beat_count=200）。**6/6 PASS，19 断言**。
- **变异验证**：`advance(n_beats)` 改 `advance(n_beats+1)`（错一拍）→ 对拍+百万拍立即失败（3/5），证明用例钉死正确性。已还原。
- 回归：`test_robot_led_mcu.gd` 11/11（127 断言）默认关下全绿，行为无变化。

### 剩余瓶颈 / 下一步

- 耦合链快进（P2 扩展）是用户主场景达虚拟 100MHz 的关键，待做。
- P3 事件化：方向链占基线 ~50%，输出无变化拍跳过动作/方向链/刷色，是耦合场景最直接的提速。

## 改造十三：P3 方向链事件化（稳态整组跳过）

### 动机

P0 基线里方向链 `dir_high+dir_low` 占每拍 ~50%。稳态（电路输出不变）时，方向口推送是纯冗余：值没变，`sent` 缓存命中，逐口本就 skip，但仍要遍历每台、读口、比对。P3 在「整组输出字未变 + 占格代次未变」时直接跳过整组的方向链遍历。

### 架构变更

- `scene/entity/sw_entity_layer_system.gd`：
  - 新增 `dir_event_driven_enabled=false`（**默认关，灰度**）、`perf_dir_skipped`、`_dir_grp_cache`（io_batch 组→`{gen,hi,lo}`，hi/lo 分相位缓存输出签名）。
  - `_dir_group_stable(g,high)`：签名=该组 `union_names(true)` 各名字的 `output_mask` 整字数组；与上一同相位签名按值比较，相同→稳态。`_dir_gen` 变（加删/移动/换绑）→缓存作废。
  - `_step_dir_links(high)`：批量 IO 台先查本组稳态（每组每相位只算一次签名），稳态则 `perf_dir_skipped+=1; continue`，跳过该台方向链。机器人（非批量）不受门控。
  - `_on_bundle_changed` 末尾 `_dir_gen+=1`：换绑电路→方向口名字变→强制重建方向链 + 作废签名缓存。
- **等价性论证**：`_dir_gen` 未变⇒无加删/移动/换绑⇒成员/位置/sent 缓存全有效；整组输出字未变⇒每口值未变⇒`sent[idx]==[v,oid]` 必匹配⇒逐口本就 skip。新台首推只可能发生在 gen 变时（缓存已作废→逐口重推）。故跳过的是「值未变→重算必得同值」的纯冗余，不漏沿、不改终态。

### 验收结果

- 新单测 `test/circuit/test_dir_event_driven.gd`：稳态开/关 24 拍逐位一致 + 稳态 `perf_dir_skipped>0`（实测 152）+ 关闭时 0；耦合 MCU→LED 链开/关逐位一致；门控单元（首次 false/同签名 true/`_dir_gen` 变后 false）。**3/3 PASS，10 断言**。
- **变异验证**：`_dir_group_stable` 的 `c[key]==sig` 改 `true`（恒稳态）→ 稳态第 2 拍 + 耦合第 0 拍不一致（2/3 失败），证明用例钉死正确性。已还原。
- 回归：`test_io_batch_parity` 3/3、`test_robot_led_mcu` 11/11（127 断言）全绿。
- **实测（headless，88 台 LED 稳态无 MCU，MEASURE=200，两次运行一致）**：
  - 方向链 `dir_high+dir_low`：关 ≈1991µs/拍 → 开 ≈1064µs/拍（**-47%**），`perf_dir_skipped=27280`。
  - 每拍总耗时：关 ≈4160µs（240Hz）→ 开 ≈3855µs（259Hz），约 **-7%**。
  - **诚实说明**：总耗时降幅小，因为 ① io 相位（`io_high`≈1800–2336µs）不被 P3 触及且占大头，两次运行间有 run-order/热节流波动；② P3 只跳过方向链「推送体」，每台门控遍历本身仍在。方向链本身的近半降幅是稳定可归因的。

### 剩余瓶颈 / 下一步

- **耦合活跃场景（用户主场景 MCU 计数每拍变）输出签名每拍变 → P3 不跳过 → 无提速**。该场景的提速靠 P2 扩展（组合链快进）与 P4（IO 原生 glue）。
- 稳态场景要进一步降 io 相位，需「整组无变化时连 io 求值也跳过」（寄存器边沿仍须采样，谨慎），留待后续。

## 改造十四：P4（部分）IO 记账去冗余 + 分段诊断（纯 GDScript）

### 动机

P0 基线里 `io_high`（每拍 IO 高相位）≈1712µs 是仅次于方向链的第二大头。勘探确认：**求值本身早已是原生**（`circuit/sim/sw_bit_batch.gd:226 tick()` 走 `SWBitBatchEval.tick_planes(...)` 整组位平面），`io_high` 的耗时不在求值，而在 GDScript **逐台记账**（读输出、刷 LED 颜色、记 data_out）。P4 的完整形态是原生 glue 把这段记账下沉 C++；本期先落「纯 GDScript 去冗余」这一低风险子集，原生 glue 留后续。

### 架构变更

- `scene/entity/sw_entity_layer_system.gd`：
  - 新增分段诊断（**默认关，零开销**）：`io_perf_split=false`、`perf_io_p1_us / perf_io_p2_us / perf_io_p3_us`。`_step_io_ents` 三遍（① 写 clk+组 tick；② 读输出+刷色+data_out；③ data_out 推右邻）各用 `Time.get_ticks_usec()` 分段计时，仅 `io_perf_split` 开启时累加。
  - `_refresh_led_color(e,b,masks)` 去冗余：**原写法无论是否批量都先 `b.read_output_bits(LED_OUT_NAMES)`（3 次逐口读）再被整字掩码覆盖**——批量台那 3 次逐口读纯浪费。改为先试整字掩码 `_out_bits_masked(...)`，`<0`（非批量/超 64 位）才回退 `read_output_bits`。批量台跳过冗余逐口读，非批量回退原路径，**结果完全一致**。

### 验收结果

- **分段实测（headless，耦合 MCU+88 LED，MEASURE=200）**：
  - 修前：`per_beat=5014µs`，`io_p1=270`、**`io_p2=1117`**、`io_p3=99`（µs/拍）。p2（读输出+刷色）占 `io_high` 大头，12.7µs/台。
  - 修后：`per_beat=4654µs`，`io_p1=269`、**`io_p2=838（-25%）`**、`io_p3=99`。每拍总耗时 **-7%**。
- 回归全绿：`test_io_batch_parity` 8/0、`test_robot_led_mcu` 127/0、`test_dir_event_driven` 10/0（LED 颜色行为被 127 断言覆盖，掩码/逐口两路等价）。
- 行为保持型优化（非语义变更），无需改老测试；既有颜色断言即守卫。

### 剩余瓶颈 / 下一步

- `io_p2` 仍 838µs：剩余成本是 `_out_bits_masked`/`_out_level_masked` 的逐台嵌套字典查找 + 函数调用链。可进一步「每组掩码整字 hoist、逐台只移位」，但有 bit-order/多字（>64 台跨字，`output_mask` 只读头 64 位字）正确性风险，留待与原生 glue 一并处理。
- **原生 C++ glue（P4 完整形态）未做**：构建链已确认可用（VS18 Community + scons + godot-cpp-47，`gdext/build.ps1`），需新 C++ 类 + `register_types.cpp` + Release 构建（参考改造六：必须 Release 链接，Debug 会 78 个 LNK1319）。
- **用户头条目标「虚拟 100MHz」的关键不在本期 IO 微优化，而在 P2 扩展：组合链快进**（把 MCU→LED 整条耦合链组合成一份大状态机再 `SWFastForward`，纯 GDScript、无构建风险），为下一步主攻方向。

## 改造十五：P2 扩展——耦合链周期快进引擎（短周期闭环虚拟 GHz；长移位链周期指数爆炸）

### 动机

P1 的「单组输入冻结」快进对耦合链 MCU→LED 不成立（每拍输入在变）。但**封闭同步系统状态有限，必入周期环**：一旦测出周期 p，前进 K 拍 = 回填环上第 `(pos+K%p)` 个快照，O(状态字数) 与 K 无关 → 虚拟频率可远超物理逐拍。本期实现整条耦合链的「周期检测 + 环上快照查表回填」引擎（纯 GDScript，组合用户自有 `SWFastForward` 之外的独立路径，不改它）。

### 架构变更

- **新文件 `circuit/sim/sw_chain_period_ff.gd`**（`class_name SWChainPeriodFF extends RefCounted`）：
  - `advance(n)->bool`：安全前提（`enabled`、无机器人动作、全 IO 批量）不满足返 false 一拍不动。检测期逐拍 `_step_beat()`（实体层六步）+ FNV-1a 哈希（全组 `reg_q` 平面 + 每台 IO 全部输入口电平）+ 录快照；首重复 → `period=p`、`_cycle_snaps=_snaps.slice(start,start+p)`；此后 `r=n%p`，`r>0` 则 `_restore(_cycle_snaps[(pos+r)%p])`，`perf_jumped+=n-r`。`detect_cap=8192`/`max_period=4096` 超限 → `disabled` 回退 `_run_plain`。
  - `_snapshot`/`_restore`：快照存 **`reg_q`/`reg_clk`/`reg_valid` 三张平面 + 每台全部输入口**；回填三平面**原样** + `mark_word_dirty` 全字置脏 + 全输入口 `set_input` + 每组 `g.tick()` + `sys._chain_refresh_outputs()`。
- **`scene/entity/sw_entity_layer_system.gd`**：`chain_ff_enabled=false`（默认关灰度）、`perf_chain_ff_jumped`、`_chain_ff`；`try_chain_fast_forward(n)`（占格代次 `_dir_gen` 变 → reset 重测）；`_chain_refresh_outputs()`（masks 缓存刷 LED 颜色/data_out）。

### 关键 bug 与修复（对拍暴露）

- **`reg_clk` 必须原样回填，不能清 0**：LED 组有纹波级联（`_cascade!=0`），末低相位 `reg_clk` 本就带「数据时钟」最后电平；旧写法清 0 + `reg_valid=-1` 令下一次 `group.tick()` 级联把这些寄存器**再锁存一遍** → `reg_q` 超出快照态分叉（对拍拍 751：快照本身正确，回填后 live `reg_q` 却变）。小跳碰巧对、大跳错。修：三平面原样回填。
- **直写 `reg_q` 须 `mark_word_dirty` 全字置脏**：否则稳态跳过（`_wact`）让上一态判为不动点的字继续被跳过 → `buf` 陈旧、组合输出分叉。
- **检测需 transient+period+1 拍**：8 LED 链 transient=16/17、period=384，首次重复在拍 401（非 400）；单测 `test_large_jump_virtual` 原 `advance(400)` 期望入环 → period=0 + Modulo by zero，改 `advance(600)`。

### 验收结果

- **新单测 `test/circuit/test_chain_period_ff.gd` 27/0 PASS**：`test_cycle_parity`（MCU+8LED，参考逐拍 2000 拍，链快进 16 个目标拍 [1,5,16,17,100,383,384,385,400,500,767,768,999,1000,1500,1999] 逐位一致，period=384）；`test_large_jump_virtual`（`advance(1e6)` jumped=999936>999000、落点==ref[600+1e6%p]）；`test_robot_falls_back`；`test_reset_on_gen`。
- **变异验证**：`_restore` 不回填 `reg_clk`（`bb.reg_clk.duplicate()`）→ 19/2 失败（cycle_parity+large_jump），证明用例钉死正确性。已还原。
- **虚拟频率实测（headless，MCU+8LED）**：基线逐拍 551µs（1815Hz）；检测 period=384 一次性 269ms；**`advance(1e6)` 仅 264µs，perf_jumped=1003392 → 虚拟 ≈3.8×10⁹ Hz（3.8GHz）**，远超 100MHz 目标。
- 回归全绿：`test_robot_led_mcu` 127/0、`test_io_batch_parity` 8/0、`test_dir_event_driven` 10/0、`test_io_fast_forward` 19/0（默认关，不破坏既有行为）。

### 剩余瓶颈 / 下一步（诚实上限）

- **长移位链周期指数爆炸，周期快进不适用主场景**：实测周期随 LED 数指数增长——8 LED period=384、16 LED period=3072（×8）、88 LED 探测 >240s/200000 拍仍未入环（推算 ~384×8¹⁰≈4×10¹¹）。LED 链是「计数器驱动的移位寄存器」，组合状态含整条链的历史，周期≈源周期×链长指数。**用户主场景 88 LED 无法靠周期检测快进**。
- **主场景虚拟 100MHz 的正解：组合仿射矩阵幂快进（whole-chain GF(2) affine）**。结构探针（`SWFastForward.setup` 单电路分类）实测：**LED 子电路 reg_count=12、cascade=0、loop=0、tier=2（GF(2) 仿射矩阵幂）、k=12**（干净的同步仿射状态机，非纹波）；**MCU sub0 reg_count=3、cascade=1（纹波）、tier=2、k=3**，sub1 无寄存器 tier=1。即整条 MCU→LED 链的拍间映射都是 GF(2) 仿射 → **可把全链寄存器（3+88×12≈1059 位）组合成一份大仿射映射 `(A,b)`，用矩阵幂 `A^K` 直接跳任意 K，无需周期检测**（绕开指数周期）。LED 若是 3 位宽×4 级移位寄存器（12=4×3），则退化为「解析延迟线」特例：第 i 台拍 t = MCU 闭式拍 (t−4i)，O(1)/台。两条路都利用仿射结构，列为 P2 扩展下一步主攻。
  - **【改造十六更正】上述「整链拍间映射仿射」的判断被实测推翻**：单电路 tier2 分类只验「clk 冻结、单 tick、寄存器次态对 Q 仿射」，而**两相位整拍 + 数据时钟 + 输出→邻居耦合（含 AND）是非线性的**——孤立单台 LED 叠加性抽检 11/15 基向量对失败。组合仿射矩阵幂不适用真实主场景，详见改造十六。
- 周期快进引擎本身已可用：对**短周期闭环**（定时器/小计数器/短链）即插即得虚拟 GHz；接线 `SWRobotTick`（自治封闭段）留后续，默认关灰度。

## 改造十六：P2 扩展——组合仿射矩阵幂引擎 + 「真实链非线性」定论（负结果，守卫与数学已验证）

### 动机

改造十五发现长移位链周期指数爆炸（88 LED 周期 ~4×10¹¹），周期快进不适用主场景。当时据单电路 `SWFastForward` tier2 分类（LED k=12 tier2、MCU sub0 k=3 tier2）推断「整链拍间映射 GF(2) 仿射」，拟把全链寄存器组合成一份大仿射映射 `(A,b)`、用矩阵幂 `A^K` 跳任意 K 绕开指数周期。本期实现该引擎并**用对拍/探针检验前提是否成立**。

### 架构变更

- **新文件 `circuit/sim/sw_affine_chain_ff.gd`**（`class_name SWAffineChainFF extends RefCounted`）：
  - 状态 = 全组活跃位 `reg_q ⊕ reg_clk`（`reg_valid` 恒 −1 常数不入态）；`_build_map` 枚举每组每批 `reg_count × next_bit` 活跃位建全局位 idx→[bb,reg,bit]，捕冻结输入。
  - **黑盒探针提取仿射矩阵**：`_probe(s)` = `_write_state` + `_restore_inputs` + `_reset_bookkeeping`（清 `dir_sent`/`_io_dirty` 强制重推）+ `_step_beat`（实体层六步）+ `_read_state`。`z=_probe(0)`、`cols[j]=_probe(ej)^z`；**叠加性抽检** `f(ej⊕el)==f(ej)^f(el)^z`（前 8 对 + 跨度对），失败 → `fail_reason="not affine"`、`disabled=true` 回退逐拍（绝不静默算错）。
  - 多字 GF(2) 矩阵：`_mat_mul`/`_mat_vec`（增广 (D+1) 行、`_awords=ceil((dim+1)/64)`，异或累加）；`_state_after(s0,n)` 按需扩幂表 + 增广 `v=[s0,1]` 逐位乘。`advance(n)`：安全前提（无机器人动作、全 IO 批量）→ `_build_map` → `dim>max_dim(1024)` 拒 → `_extract` → `_state_after` → 回填 + `g.tick()` + `_chain_refresh_outputs`。
- **`scene/entity/sw_entity_layer_system.gd`**：未新增接线（仿射引擎独立、默认不挂），仅复用既有 `_step_io_ents/_step_dir_links/_flush_io_dirty/_step_io_low/_chain_refresh_outputs`。

### 关键发现（定论：真实主场景非线性，通用快进不适用）

诊断探针 `_tmp_affprobe`（已删）测 determinism `f(0)==f(0)`、superposition `f(e0⊕e1)==f(e0)⊕f(e1)⊕z`、前 6 基向量 15 对扫描：

| 场景 | determinism | superposition | 结论 |
|---|---|---|---|
| 孤立 1 LED（spaced，无耦合，input_west 恒 0，dim24） | true | **FALSE（11/15 bad）** | led.swcir 整拍映射 genuinely 非线性，与耦合无关 |
| spaced 3 LED | true | (0,1)=true 但 3/15 bad | 部分位仿射、整体非 |
| coupled 2 LED（无 MCU） | true | FALSE（9/15 bad） | 输出耦合 AND 非线性 |
| MCU+1LED / MCU+4LED | **FALSE** | 15/15 bad | MCU 仍有隐藏簿记态（ripple 级联/native `_wsnap` 稳态跳过/`_step_io_ents` 缓存），`_reset_bookkeeping` 未清尽 |

- **根因**：单电路 `SWFastForward` tier2 只验「clk 冻结、单 tick、寄存器次态对 Q 仿射」，**不覆盖两相位整拍 + 数据时钟 + 输出→邻居耦合（含 AND）的非线性**。MCU ripple 进位含 AND、LED 输出耦合含 AND → 整链非线性。改造十五「整链仿射」推断被推翻（已在该节加更正注）。
- **决策**：组合仿射矩阵幂**不适用真实主场景**；周期检测又指数爆炸 → **主场景虚拟高频不能靠通用快进（周期/仿射两条通用路都被实测堵死）**。仿射引擎保留为「真仿射电路（纯计数器/移位、无 AND 耦合）的正确工具 + 安全守卫」。**主场景真实提速的正解转 P4 原生位平面 glue（提真实 Hz）+ P3 事件化 + P5 LOD**；虚拟 100MHz 只对闭式/短周期/真仿射电路诚实可达。

### 验收结果

- **重写单测 `test/circuit/test_affine_chain_ff.gd` 46/0 PASS**（不再假设真实链仿射）：
  - ① 矩阵幂数学正确性（无需 saves，手工 dim=3 GF(2) 线性映射 `s0'=s1, s1'=s2, s2'=s0⊕s1`，增广矩阵 `M=[2,4,3,8]`）：`test_matrix_power_matches_iteration`（4×8 组 (s0,n) vs 逐拍迭代）、`test_matrix_power_homomorphism_and_large_jump`（`f(a+b)=f(b)∘f(a)` + 百万拍分段迭代落点）、`test_mat_mul_associative`（结合律 + M³·v）。
  - ② 安全守卫（需 saves）：`test_guard_rejects_nonaffine_real_chain`（MCU+4LED `advance(1)=false`、`disabled=true`、`fail_reason` 含 "not affine"）、`test_robot_falls_back`、`test_dim_limit_falls_back`（max_dim=1）。
- **变异验证**：`_mat_mul` 的 `acc[y]^=bj[y]` → `acc[y]|=bj[y]`（GF(2) 异或改或）→ **35/11 失败**（数学用例全挂），证明套件钉死矩阵幂正确性。已还原。
- **回归全绿**：`test_group_fast_forward` 23/0、`test_chain_period_ff` 27/0、`test_io_batch_parity` 8/0、`test_io_fast_forward` 19/0、`test_dir_event_driven` 10/0、`test_robot_led_mcu` 127/0（仿射引擎独立、默认不挂，不破坏既有行为）。

### 剩余瓶颈 / 下一步

- 仿射引擎对**真仿射电路**可用（数学已证），但缺一个「真仿射多实体测试场景」做全管线 `_extract→_state_after` 端到端验证（现有数学测试用手设矩阵，守卫测试用真实非线性链）；后续可造合成仿射 .swcir 补全管线对拍。
- **主场景（88 LED 非线性链）真实提速主攻 P4**：原生 IO 位平面 glue（`gdext` C++，构建链 VS18+scons+godot-cpp-47 已确认）+ IO 掩码整字 hoist（降 `io_p2` 838µs）+ P3 机器人动作/检测事件化 + P5 LOD。这些提的是**真实 Hz**，对非线性链诚实有效。
- 虚拟 100MHz 的诚实口径：仅闭式/短周期闭环（改造十五，虚拟 GHz）/真仿射电路可达；非线性长链只能靠真实 Hz 提升 + 感知抽稀让玩家「感知不到」差异（P5/P6）。

## 改造十七：P4 IO 掩码整字 hoist（纯 GDScript，io_p2 再降 31%）

### 动机

改造十四把 `io_p2`（读输出+刷色+data_out）从 1117 降到 838µs，但剩余成本仍是逐台嵌套字典查找 + 函数调用链：`_out_bits_masked` 对 3 个 LED 输出名**每名都重入 `_out_mask_of`**，每次重新校验实体（io_slot/bundle/io_batch 三比较）+ 重取 `masks[g]` + 位号检查；`_out_level_masked` 也经 `_out_mask_of` 一层函数调用。88 台×4 名 ≈ 352 次重校验/重查找，纯浪费。

### 架构变更（行为保持）

`scene/entity/sw_entity_layer_system.gd`：
- `_out_bits_masked`：组掩码字典 `mm=masks[g]` **只取一次**，逐名只做 `mm.get(nm)`（懒 `output_mask`）+ 移位拼位；实体校验/位号检查只在入口做一次。
- `_out_level_masked`：批量台直接取 `mm` 一次 + 一次移位返回，**不再经 `_out_mask_of` 函数调用层**；非批量/位越界（bit>=64）回退 `output_level`，语义不变。
- `_out_mask_of` 保留（兼容），热路径不再调用它。
- 回退语义完全保持：非批量台 / bit>=64（88 台跨 2 字，`output_mask` 只读头 64 位字）仍走 `read_output_bits`/`output_level` 逐口读。

### 验收结果

- **实测（headless，MCU+88LED，MEASURE=200，io_perf_split，两次一致）**：`io_p2` **838→580µs（-31%）**；每拍 4654→4475µs（约 -4%，223Hz）；io_p1≈276、io_p3≈104 不变。
- **回归全绿**：`test_io_batch_parity` 8/0、`test_robot_led_mcu` 127/0（含全部 LED 颜色断言，掩码/逐口两路等价）、`test_dir_event_driven` 10/0、`test_io_fast_forward` 19/0。
- 行为保持型微优化，无需改老测试；既有颜色/对拍断言即守卫。

### 剩余瓶颈 / 下一步

- `io_p2` 仍 580µs：剩余是逐台 `mm.get`（4 次字典查找）+ `_refresh_led_color`/`led_color_index`/`_apply_led_color` 调用链。再降需「每组按名字 id 紧凑数组、逐台纯数组访问+移位」或**原生 C++ glue**（把 clk 写/输出读/data_out 推搬进 gdext，连 io_p1+p2+p3≈960µs 一并降）。
- 原生 IO 位平面 glue（P4 完整形态）仍为下一步主攻：构建链 VS18+scons+godot-cpp-47 已确认（参考改造六 Release 链接教训）。

## 改造十八：P6 虚拟/实算双频率口径（纯 GDScript，已完成）

### 动机

用户问「频率能到 100MHz 吗，取巧也行只要玩家感知不到」。快进（P1/P2）让电路一帧跳成千上万拍，但 CPU 并没逐相位算它们——若面板仍按「调度拍数/墙钟」报频率，会把跳拍当成真算，读数虚高且误导。需把**虚拟频率**（逻辑拍/墙钟，含跳拍）与**实算频率**（CPU 真逐相位算/墙钟）分开，诚实显示，并文档化 100MHz 可达路径与上限。

### 架构变更

- `scene/sw_robot_tick.gd`：新增 `real_hz`/`_real_beats`；`get_virtual_hz()`（=`actual_hz` 别名）/`get_real_hz()`；`pause()` 双清零。**`actual_hz` 语义保持不变**（虚拟/调度口径，含快进跳拍），既有 `test_robot_runtime` Hz 断言不破坏。
- **`_physics_process` 重构（关键 bug 修复）**：把 `write_beat_period`+`batch begin`+`ff try`（`ff_done`/`ff_beats`）移到 Hz 窗口结算**之前**，`_real_beats += n_half*0.5 − (ff_done?ff_beats:0)`，窗口用本帧已确定的拍数结算。修前实算扣减落在窗口结算之后 → ff 场景一帧 lag（real_hz 虚高 769Hz=200/0.26）；修后≈0。墙钟每帧仍累（含 n_half=0，保低频窗口）；side-effect 顺序保持（write_beat_period→batch begin→try_fast_forward_io）。
- `performance/sw_performance_monitor.gd`：`_update_actual_hz_label` 读 `get_real_hz`，虚拟>实算×1.05+0.01 时显示「虚拟 X / 实算 Y」否则「实际刷新率: X」；`_format_hz` 补 GHz(≥1e9)/MHz(≥1e6) 档；标签宽 210→320、tooltip 双口径说明。

### 验收结果

- **新单测 `test/circuit/test_virtual_real_hz.gd` 13/0**：无快进实算==虚拟、快进虚拟≫实算且实算≈0、实算≤虚拟恒成立、暂停双清零、虚拟别名==actual_hz。
- **变异验证**：去掉实算扣减（`_real_beats += n_half*0.5`）→ **11/2 失败**（ff 场景实算==虚拟），证明用例钉死双口径。已还原。
- **回归**：`test_io_fast_forward` 19/0；`test_robot_runtime` 的 Hz/adapt 用例全过（reports_actual_hz 49.9≈50、drops_when_limited、pause_clears、resume_resets、adapt_speed×4）——`actual_hz` 既有语义未破坏。该文件 23 条失败为 headless 写不了 user://saves 造不出电路 bundle 的既有问题（改造十已记），与本次无关。逻辑场景 `test_clock_hz.gd` 口径未触碰。

### 剩余瓶颈 / 下一步

- 用户_lost 的 CLOCK_DISPATCH_HZ 时钟分派模型（git 事故永久损失）需用户重新提供意图才能重建。
- P5 LOD 降频与虚拟口径联动（离屏台只跑快进/降频，面板实算随之降）。
- 100MHz 上限表与取巧路径已文档化：`docs/电路频率上限与100MHz路径.md`（闭式/短周期/真仿射→虚拟 GHz 已实测；主场景非线性长链→通用快进不适用，真实 Hz 靠 P4 原生 glue+P3+P5）。

## 改造十九：P2 扩展周期快进接线 SWRobotTick + 双口径精确化（纯 GDScript，默认关灰度）

### 动机

改造十五的周期快进引擎 `SWChainPeriodFF` 已验证（27/0、短周期虚拟 3.8GHz），但只在单测里调，没接进游戏节拍器。本改造把它接进 `SWRobotTick`，让短周期闭环电路在游戏内一帧多拍时真正用上虚拟高频；同时修正双口径——检测期逐拍实跑不能被误扣成「虚拟跳」。

### 架构变更

- `scene/sw_robot_tick.gd`：`_physics_process` 的快进分支在 P1 `try_fast_forward_io` 失败后回退到 `try_chain_fast_forward`（耦合链周期快进）。新增 `ff_virtual`：P1 全虚拟=`ff_beats`；chain FF=`entity_system.chain_ff_last_virtual`（仅查表跳的拍，检测实跑不扣）。Hz 窗口 `_real_beats += n_half*0.5 − ff_virtual`。逻辑 `beat_count += ff_beats` 不变（含实跑+虚拟）。
- `scene/entity/sw_entity_layer_system.gd`：新增 `chain_ff_last_virtual`；`try_chain_fast_forward` 成功时 `= _chain_ff.last_advance_jumped`，失败置 0。
- `circuit/sim/sw_chain_period_ff.gd`：新增 `last_advance_jumped`（本次 advance 虚拟跳拍数，入口置 0）。**修正虚拟跳计数口径**：已入环分支 `perf_jumped += n`（原 `n−r`，余数也查表故全虚拟）；入环分支 `perf_jumped += rem`（原 `rem−r`，检测 `run` 拍实跑、`rem` 拍含余数全查表）。使实算口径精确。
- **安全性**：IO 实体 `trace_active` 恒 false（不采样时序图）→ 快进不破坏采样；开电路界面接管后 `bundle != io_slot` → chain FF 拒绝→逐拍（开/关一致）；检测摊在每帧正常拍里无单帧尖峰，`detect_cap=8192` 后永久 disabled 零开销；默认 `chain_ff_enabled=false` 灰度。

### 验收结果

- **新单测 `test/circuit/test_chain_ff_wiring.gd` 27/0**：接线虚拟跳+终态对拍（beat_count=3000、period>0、虚拟频率≫实算、终态==逐拍参考）；检测期 `last_virtual=0`/入环帧 `=199`（余数，检测 1 拍实跑不扣）；长周期（detect_cap=50 模拟）→永久 disabled 回退不崩；默认关→不创建引擎、实算==虚拟。
- **变异验证**：chain 分支 `ff_virtual=ff_beats`（误扣检测实跑）→ **26/1 失败**（虚拟≫实算断言挂），证明钉死双口径接线。已还原。
- **回归全绿**：`test_chain_period_ff` 27/0（口径改 `n` 后 large_jump jumped=1000000 仍过）、`test_virtual_real_hz` 13/0、`test_io_fast_forward` 19/0、`test_robot_led_mcu` 127/0。
- **端到端集成验证**：headless 加载真实机器人场景 `res://scene/robot/sw_robot_scene.tscn`（含用户存档，现 **114 台 IO**）跑 150 帧无崩溃无脚本错误：`io=114 entities=114 beats=60 virtual_hz=48.8 real_hz=48.8 chain_ff_jumped=0 dir_skipped=0`——默认关灰度下虚拟==实算（≈50Hz 默认节拍）、快进/事件化均未介入，既有行为零回归。

### 剩余瓶颈 / 下一步

- 主场景 88LED 长链周期指数爆炸（改造十五/十六定论）→ 接线后仍走检测→disabled→逐拍回退，**无虚拟高频**（预期，安全）。虚拟高频只对短周期闭环电路生效。
- P5 LOD：渲染已视口剔除（`sw_draw_manager` 区块加载/卸载），visual culling 冗余且易 reintroduce 旧色 bug，暂缓；仿真 LOD 受耦合约束（整簇降频需全簇离屏）。
- 主场景真实 Hz 提速仍靠 P4 原生 glue（deferred：方向链占 64% 才是大头 + C++ 构建删 dll 风险）+ P3 剩余事件化。

## 改造二十：P3 剩余——IO 刷色事件化（稳态整组颜色不变跳过 _refresh_led_color，纯 GDScript，默认关灰度）

### 动机

P3（改造十三）已把方向链推送事件化，但 `_step_io_ents` 第二遍（io_p2）仍逐台调 `_refresh_led_color`。改造十七 hoist 后 io_p2 仍 ~570µs/拍（88 台稳态），其中刷色调用链（led_color_index→_apply_led_color）占大头。稳态下整组 LED 颜色输出字不变 → 每台颜色必不变（`_refresh_led_color` 内部本就有 `idx==e.led_color` 同色早退）→ 可整组跳过刷色，省调用开销。

### 架构变更

- `scene/entity/sw_entity_layer_system.gd`：
  - 字段 `_io_refresh_cache: Dictionary`（组→{gen,sig}）、`io_refresh_event_driven_enabled=false`（默认关）、`perf_io_refresh_skipped=0`。
  - 新 helper `_io_group_refresh_stable(g, masks)->bool`：sig=该组 `ACTIONS.LED_OUT_NAMES`（led_out_0/1/2，**只颜色名，data_out 不参与**）的 output_mask 整字数组；按 `_dir_gen` 代次作废（换绑/加删/移动→重建）；同签名→true（稳态跳过）。
  - `_step_io_ents` p2：LED 刷色前门控，批量台且 `0<=bit<64`（output_mask 只读头 64 位字）才组级判稳态；稳态→`perf_io_refresh_skipped+=1` 跳过 `_refresh_led_color`，否则照常。**data_out 仍逐台读**（p3 推右邻要用，1 名掩码便宜）；beat_ticks/trace 不变。
- **等价性**：整组颜色输出字未变⇒每台 led_color 必不变⇒跳过与逐台调（内部同色早退）结果一致。gen 检查保证成员/位置变化时缓存作废。bit>=64 回退逐台。
- **与 _flush_io_dirty 的关系**：脏台颜色由 `_flush_io_dirty`（line2145）补刷，p2 跳过被掩盖；稳态无脏台→p2 是唯一刷色→跳过真省。

### 验收结果

- **新单测 `test/circuit/test_io_refresh_event.gd` 10/0**：稳态 24 拍开/关逐位一致 + on `perf_io_refresh_skipped=92>0` + off==0；耦合 MCU+4LED 24 拍开/关逐位一致；门控（真实组首次 false/同签名 true/_dir_gen+=1 后 false）。
- **变异验证**：签名比对 `c["sig"]==sig` 反成 `!=` → 稳态第二次误判非稳态 → skips=0 → 「稳态 skips>0」断言失败（**10/1**），证明钉死签名比对方向。已还原。（教训：forced-true 变异不被 parity 抓——稳态颜色本就不变、耦合脏台由 flush 补刷；反相比对才是有效守卫。MockGrp 内部类作 Dictionary key 会致 headless 清理崩溃，门控测试用真实组更稳。）
- **回归全绿**：`test_dir_event_driven` 10/0、`test_io_batch_parity` 8/0、`test_robot_led_mcu` 127/0。
- **实测（headless 88LED 稳态无 MCU，MEASURE=200，两次一致）**：io_p2 **570→442µs（-22%）**；每拍 2745→2622µs（364→381Hz，-4.5%）；`perf_io_refresh_skipped=12800`。io_p1/io_p3 不变。

### 剩余瓶颈 / 下一步

- 收益场景相关：**稳态**（颜色不变）io_p2 -22%；**耦合活跃**（MCU 计数每拍变→颜色变/脏台 flush 补刷）不跳过→无提速（与改造十三同性质）。
- io_p2 仍 442µs=逐台 data_out 读 + 门控遍历 + 未跳过台刷色；再降需紧凑数组化或原生 C++ glue（P4 完整形态，deferred）。
- P5 仿真 LOD（整簇离屏降频）/ P4 原生 glue 仍待用户决策。

## 改造二十一：重建丢失的 CLOCK_DISPATCH_HZ 时钟分派（用户授权 m05554）

### 动机

早期 git checkout 事故永久丢失了用户的逻辑场景时钟分派重构（`set_clock_hz`/`get_clock_hz`/`clk_gap_usec`/`get_cycles_per_step`/`_take_cycles` 全缺，HEAD 亦无），`sw_build_layer_system.gd` 只剩占位 `const CLOCK_GAP_USEC:int=1`（每帧推进）。面板时钟滑动条因 `has_method` 守卫静默失效。用户自有未跟踪测试 `test/circuit/test_clock_hz.gd` 钉死了完整契约，据此重建（无需用户额外给意图）。

### 架构变更

- `layers/build/sw_build_layer_system.gd`：删占位 `CLOCK_GAP_USEC`，新增分派口径——
  - 常量 `CLOCK_DISPATCH_HZ=30.0`（相位/批量分界）、`CLOCK_BATCH_GAP_USEC=31250`（高频档固定闸门≈32Hz，比 30Hz 密一点抵 60fps 帧量化）、`CLOCK_MAX_HZ=100000.0`（上限 100kHz；后续提到 100MHz，见改造三十一）。
  - 字段 `clk_gap_usec=16667`（默认 30Hz）/`_clock_hz=30.0`/`_cycles_per_step_f=1.0`/`_cycle_acc=0.0`。
  - `set_clock_hz(hz)`：clampf(1,1e5)；≤30Hz→`clk_gap_usec=round(1e6/(2hz))`+每次 1 拍；>30Hz→`clk_gap_usec=31250`+每次 `hz/30` 拍。`get_clock_hz()`/`get_cycles_per_step()=maxi(1,int(_cycles_f))`/`_take_cycles()`（浮点拍数累加零头器取整，45Hz=1.5 拍/次→1,2 交替 90 次=135，不永远少算）。
  - `tick()` 闸门改 `clk_gap_usec`；`buildSignalsChanged(seeds,true,false,cycles)` 第 4 参 `cycles=_take_cycles()`（高频档批量走 `_expr_advance→run_ticks`，整段循环留 C++）。
- **批量机器本就完好**（`circuit/sw_cirucit_control.gd` 事故未损）：`buildSignalsChanged(...,cycles)`/`_expr_advance`/`_resolve_clk_slot`/`dbg_advance_cycles` 均在，重建只需补分派口径与 tick 接线。
- **面板接线自动恢复**：`performance/sw_performance_monitor.gd:599/613/634` 早已用 `has_method` 调 `set_clock_hz/get_clock_hz/get_cycles_per_step`，方法补回即生效（逻辑场景滑动条→set_clock_hz；机器人场景→tick.set_period）。

### 老测试同步修正

- `test/circuit/test_clock_hz.gd` ③ `dbg_advance_cycles==100` 改 `>=100`：`dbg` 是全场景所有 backend 推进拍数之和，被批量驱动的时钟电路记 100、其它 `clk_slot<0` 电路各记 1（「计数器」是多电路存档，实测 102）。退回逐拍时总数=电路数（个位数）远小于 100，`>=100` 仍钉死「批量真把 100 拍传下去」；寄存器终态对拍（qa==qb）已另行证明逐拍语义一致。原 `==100` 误设单电路存档。

### 验收结果

- `test_clock_hz` **34/0 PASS**（roundtrip/dispatch_rule/high_hz_batches/slider 四用例全过；重建前 16/3）。
- **变异验证**：`_cycles_per_step_f=hz/30`→`hz/60`→**30/4 失败**（get_cycles_per_step 断言挂），证明用例钉死分派规则。已还原。
- **回归**：`test_build_tick_switch` 25/0（逻辑 tick 恢复 30Hz 默认+批量不破坏）；`test_build_io_debug` 60/5（5 条既有 headless 写不了 user://saves，非本次）。

### 剩余瓶颈 / 下一步

- 逻辑场景时钟分派已恢复契约口径；真实高频档（>30Hz）批量推进的端到端帧率收益待 P4 原生 glue 进一步放大（run_ticks 已在 C++，但 IO/方向链记账仍 GDScript）。
- 下一步 P5 仿真 LOD（用户授权）→ P4 完整原生 IO glue（备份 dll）。

## 改造二十二：P5 LOD——离屏脏区块延迟重建（用户授权 m05554，默认关灰度）

### 动机

P5 原计划「离屏/远处电路降频或只快进」。勘探后定论：**逐台降频仿真不可行**——①渲染早已视口剔除（`core/manager/sw_draw_manager.gd:765 on_view_rect_changed` 区块加载/卸载/分帧限流/软缓存复用现成），离屏区块本就不画；②耦合链（MCU→LED 方向链）降一台拍频会破坏链上在途数据时序，整簇降频需全簇离屏且收益依布局。故改做**安全且行为保持**的「离屏脏区块延迟重建」：仿真照常跑，只省离屏区块的重建提交。

### 架构变更（`scene/entity/sw_entity_layer_system.gd`）

- 字段：`lod_render_cull_enabled=false`（默认关灰度）、`_lod_view_rect:Rect2`、`_lod_view_valid=false`、`perf_chunks_culled:int`。
- 新增 override `on_view_rect_changed(view_rect:Rect2, speed_vec:Vector2)`：捕获视口（世界像素）+ `_lod_view_valid=true` + `super`（base `core/system/sw_layer_system.gd:39` 空 pass）。转发链 `scene/sw_entity_layer.gd:61 → layers/sw_layer.gd:74 super → layer_system.on_view_rect_changed`。
- `flush_render`：cull 开且视口有效时，`cw=float(SwDefine.GRID_SIZE.x*SwDefine.CHUNK_SIZE)`（=2048），`vr=_lod_view_rect.grow(cw)`（外扩一区块防 pop-in）；遍历 `_dirty_chunks`，`cr=Rect2(Vector2(k),Vector2(cw,cw))`，`vr.intersects(cr)`→收 chunks，否则留 `deferred[k]=true`+`perf_chunks_culled+=1`；`_dirty_chunks=deferred`（**保留离屏脏标记**）。非 cull/视口未知分支照旧全提交 clear。`perf_dirty_chunks+=chunks.size()`。

### 等价性 / 无回卷旧色论证

- 仿真不剔（耦合状态完整）、`e.led_color`/`draw_item.tint_color` 每拍照常更新（`_refresh_led_color`/`_apply_led_color` 不门控）。
- 离屏脏标记**保留不丢**，进视野后下一次 `flush_render` 自然补刷；`sw_draw_manager` 进视野本就用当前内容重铺（`_chunkHasBuildCache`）。⇒ 不跳过任何颜色状态，无原始 bug「取消选中露旧色」风险。
- 视口未知（`_lod_view_valid=false`）安全回退全提交。坐标空间一致：viewRect 与 `e.grid_pos` 均世界像素，`SwCommon.GetChunkPos`（`com/sw_common.gd:59`）= floor(worldPos/2048)*2048。

### 验收结果

- 新单测 `test/circuit/test_lod_render_cull.gd` **36/0 PASS**：离屏推迟/在屏提交、进视野补刷、默认关全提交、视口未知全提交、真实 saves MCU→4LED 链 cull 开/关 `led_color` 逐拍逐位一致（headless view null，靠 `_dirty_chunks` 移除 + perf 计数观测提交）。
- **变异验证**：`vr.intersects(cr)`→`true`（恒提交）→ **32/4 失败**（离屏保留/perf_chunks_culled>0/只提交1个/首次推迟），证明钉死剔除行为。已还原。
- **回归全绿**：`test_dir_event_driven` 10/0、`test_io_refresh_event` 10/0、`test_robot_led_mcu` 127/0。

### 剩余瓶颈 / 下一步

- 收益有限且场景相关：省的是离屏脏区块重建提交；仿真（方向链占 64% + io 相位）因耦合不能剔，主场景帧率收益主要在大场景离屏台多时。默认关灰度。
- 逐台/整簇降频仿真受耦合约束暂缓；时序图抽稀 N/A（IO 台 trace_active 恒 false）。
- 下一步 P4 完整原生 IO 位平面 glue（用户授权，先备份 sw_expr_eval.dll）。

## 改造二十三：P4 IO 组级原生位平面胶水 SWIoBatchGlue（用户授权 m05554，默认关灰度）

### 动机

IO 位平面组 `SWIoBatch.tick()` 此前仍 GDScript 逐子电路 `bb.tick()` + 纹波级联/组合环收敛（`duplicate()`+`==` 每轮）。机器人组早有 `SWBitBatchGlue` 一次跨语言整组推进，IO 组缺对标物。用户授权做 P4 原生 glue（先备份 dll）。

### 架构变更

- **新 C++ 类 `gdext/src/sw_io_batch_glue.h/.cpp`（`SWIoBatchGlue`，RefCounted）**：
  - `setup([evals, slot_counts, cascade, loop])`：收每子电路 `SWBitBatchEval`（`Object::cast_to`+`Ref`，校验 `is_ready`/`regs_ready`）+ 容量 + 级联/环标志；长度须 == sub_count。
  - `tick_group(planes, steadies)`：按值收 9 平面/子电路（`buf/d_snap/reg_q/reg_clk/reg_valid/_wsnap/_wact/_wdirty/_wchg`）→ 尺寸校验 → `ptrw` 一次 COW → 逐子电路 `tick_raw`（裸指针）一次 + 级联 ≤12 轮（`memcpy` reg_q 快照→tick→`memcmp` 相等 break）+ 环 ≤6 轮（buf 快照同理）→ `[ok, 9*sub 平面]` 接回。**收敛快照/比较是裸指针 memcmp，不再 GDScript duplicate()+==**。语义镜像 `SWIoBatch.tick`。
  - `extract_outputs([masks, bits, n])`：4 个整字掩码（led_out_0/1/2、data_out）→ 逐位 `color=led_color_index(b3)`/`data`，返回 `PackedInt32Array[2n]`。
  - 单 Array 形参（多 packed array 坏栈 signal 11）；段表 `std::vector` 副本不缓存 PackedArray 裸指针（悬空段错误）。
- `gdext/src/register_types.cpp`：`#include`+`GDREGISTER_CLASS(SWIoBatchGlue)`（additive，用户 M 文件只增不改）。
- **`circuit/sim/sw_io_batch.gd`**：字段 `native_tick_enabled=false`/`_glue=null`/`_glue_gen=-1`；`_ensure_glue()`（所有子电路 `using_native`+`_native_regs_ok`+`_native!=null` 才建，扩容 gen 变重建，`ClassDB.class_exists` 否→null）；`tick()` 顶部原生快路径（建 9 平面 Array+steadies→`glue.tick_group`→`ok==true` 接回 return；`ok=false` 落 GDScript 兜底，绝不静默算错）。
- **`scene/entity/sw_entity_layer_system.gd`**：`io_native_glue_enabled=false`（默认关灰度）；`_io_group_for` 建组时 `grp.native_tick_enabled=io_native_glue_enabled`；两处 `for g in grps: g.tick()` 前同步 flag（运行时 toggle 生效）。

### 验收结果

- 新单测 `test/circuit/test_io_native_glue.gd` **62/0 PASS**：①类存在；②原生真 engaged（`mcu.io_batch._glue!=null`+`is_ready()`，杜绝静默回退让对拍空转）；③真实 saves MCU（cascade=1）+4LED 链原生开/关 24 拍可观测输出逐位一致；④`extract_outputs` 16 台确定性掩码 vs `ACTIONS.led_color_index`/data 位逐位一致。
- **变异验证**：去掉 `tick_group` 首次 `tick_one(i)`（LED 无 cascade/loop→整组不求值）→ **38/24 失败**（24 拍全分叉），证明钉死核心求值。已还原。（另试去掉级联收敛未挂——MCU 测试场景 1 拍即收敛，未触发多轮，故核心求值变异才是有效守卫。）
- **回归全绿**：`test_io_batch_parity` 8/0、`test_robot_led_mcu` 127/0、`test_gdext_smoke` 32/0。
- **构建**：dll 先备份 `_dll_backup/windows/template_debug|release/sw_expr_eval.dll`（工作区内）；内联 scons（vcvars64 VS18 + python -m SCons + godot-cpp-47）debug+release 均 EXIT=0；`test_gdext_smoke` 确认重建 dll 加载正常。

### 诚实性能结论（关键）

- **114 台 IO 实测（批量路径同口径，WARMUP=20/MEASURE=200）存在强测量序效应**：先测者快、后测者慢 ~20–35%（热节流/缓存），且 `dir_high/dir_low`（不用胶水）也均匀变慢→序效应非胶水本身。off 先 on 后：6290µs/159Hz vs 8654µs/115.6Hz；on 先 off 后：6826µs/146.5Hz vs 8230µs/121.5Hz。
- **取各自首测（最干净）对照**：off `io_high`=1361µs vs on `io_high`=1462µs → **胶水使 io_high ~+7%（净负）**；`dir_high` 两 run 差 ~8.7% 属 run 间噪声（与胶水无关）。
- **根因**：求值早已原生（`sw_bit_batch.gd:226` 走 `SWBitBatchEval.tick_planes`）；LED 组**单子电路、无 cascade/loop**，GDScript `tick()` 本就只是 `bb.tick()`（建 9 数组+native call+接回）。胶水再加一层 marshalling（`SWIoBatch.tick` 建 9 平面 Array+steadies → `glue.tick_group` C++ 再包+ptrw+tick_raw+接回 → `SWIoBatch` 再接回）→ 单子电路无收敛场景**净中性偏负**。MCU 2 子电路 cascade=1 省收敛但只 1 台 1 位可忽略。
- **结论**：P4 胶水**对主场景（单子电路 LED、求值已原生）无提速、略反慢**，故**默认关**；保留为**多子电路 + 重收敛电路**的正确工具（memcmp 收敛省 GDScript duplicate+compare，已对拍+变异验证）。**真实瓶颈是方向链（占 64%）+ 逐台记账，本胶水不触及**。

### 剩余瓶颈 / 下一步

- 要真提速主场景：①方向链 SoA 原生化（邻居 Dictionary→packed-array，更大工程）；②持久 C++ 批状态避免每拍平面 marshalling（GDScript 所有权是根本约束）。两者收益上限仍受方向链占比限制。
- 虚拟 100MHz 仅闭式/短周期/真仿射电路诚实可达（已证主场景非线性链周期/仿射均不适用，见改造十五/十六）。
- 至此用户 m05554 三项授权（CLOCK_DISPATCH_HZ 重建 / P5 LOD / P4 原生 glue）全部落地并验证；P4 以「正确+对拍+诚实负结果」交付，不谎报提速。

---

## 改造二十四：方向链 SoA 原生化（P4 续，真实提速 dir −66% / 总拍 −38%）

### 动机

改造二十三诚实结论指出：求值早已原生，主场景真实瓶颈是**方向链 `_step_dir_links`（占每拍 ~64%）+ 逐台记账**。用户 m06021「开始干吧[方向链 SoA 原生化]」→ 把方向链的「读发送方输出位 → 比对 sent 缓存 → 收集变更」搬进 C++ 持久 SoA 内循环，消掉 GDScript 逐 link 的函数调用 + Dict/Array 索引 + variant 装箱。

### 设计（Step A：原生 scan，写回仍 GDScript）

- **新 C++ 类 `SWDirLinkGlue`**（`gdext/src/sw_dir_link_glue.h/.cpp`，RefCounted，`register_types.cpp` additive 注册）：
  - 持久 SoA：每 link 存 `swi`（发送方输出整字下标 i32）/`sbit`（位 &63 i32）/`rid`（接收方 instance_id i64）+ `sent_val`（初 −1）/`sent_id`（初 0）。
  - `setup(Array[swi,sbit,rid])→bool`；`scan(PackedInt64Array sender_words)→PackedInt32Array[li,v,...]`：`v=(words[swi]>>sbit)&1`，`sent_val==v && sent_id==rid` 跳，否则乐观更新 sent + emit；`reset_sent(li)` 回 −1/0；`is_ready()/size()`。
  - **单 Array 形参**（多 packed array 坏栈 signal 11）；scan 只读 sender_words（按值收），不持有 GDScript 平面裸指针。
- **GDScript 集成 `scene/entity/sw_entity_layer_system.gd`**：
  - 字段 `dir_native_enabled=false`（默认关灰度）/`_dir_glue/_dir_glue_gen/_dir_glue_ok/_dir_link_meta/_dir_sender_keys/perf_dir_native_changes`。
  - `_step_dir_links` 顶部：`if dir_native_enabled and _ensure_dir_glue(): _step_dir_links_native(high); return`，否则原 GDScript 路径。
  - `_ensure_dir_glue()`：`_dir_gen` 变（加删/移动/换绑）→重建；遍历 `_dir_ents` 建 `dir_links`；**仅收发双方都是批量 IO**（`io_slot!=null && bundle==io_slot && io_batch!=null`）才纳入，任一非批量→整段回退 GDScript（机器人方向口仍逐台）。sender 键 = `(io_batch 实例 id, 输出名)`，每键调一次 `output_words` 取字数，link SoA `swi=base+(bit>>6)`/`sbit=bit&63`。
  - `_collect_dir_sender_words()`：每相位收集发送方输出**整字**（#键×字数，小数组，非整平面）→ marshalling 极轻（区别 P4 整平面双层）。
  - `_step_dir_links_native()`：scan 返回变更 → 逐条 `read_input_level` 前后比对 + `_write_dir_in` + `sent[idx]=[v,oid]`（同步回 `e.dir_sent` 供关闭原生时无缝回退）+ 值变 `_mark_io_dirty`；收发方失效 `reset_sent`（下次重推，匹配 GDScript alive 跳过）。
- **`SWIoBatch.output_words(name)→PackedInt64Array`**（`circuit/sim/sw_io_batch.gd`，`output_mask` 后）：全字 OR（`output_mask` 只头字，>64 台组高字会漏；原生读全字更正确）。
- **语义对齐**：sent 单缓存跨高低相位振荡（与 GDScript `e.dir_sent` 一致，非 P3 分相位签名）；原生分支 bypass P3 门控（scan 本身 sent 比对即事件驱动，稳态组读少量字 C++ 比对无变更，等价 P3 跳过且更正确）。

### 验证

- **新单测 `test/circuit/test_dir_native_glue.gd` 12/0 PASS**（6 用例）：①类存在；②原生真 engaged（`_dir_glue_ok+is_ready+size>0`）；③小链 4LED（words=1）native on/off 24 拍逐位一致；④**多字 88LED（words=2，bit≥64 走第二字）**逐位一致；⑤活跃链 `perf_dir_native_changes>0`；⑥稳态（无 MCU）逐位一致。
- **变异验证**：scan 的 `if(sent_val[i]==v && sent_id[i]==rid[i])`→`if(true)`（永不推送）→重建→**8/4 失败**（小链/多字/活跃/稳态对拍挂）→还原→重建→**12/0**。证明用例钉死推送正确性。
- **回归矩阵 round8 全绿 18 套件 562 断言 0 失败**：dir_native_glue 12 / dir_event_driven 10 / io_refresh_event 10 / io_batch_parity 8 / io_native_glue 62 / robot_led_mcu 127 / gdext_smoke 32 / register_cascade 8 / clock_hz 34 / lod_render_cull 36 / group_fast_forward 23 / chain_period_ff 27 / fast_forward 43 / io_fast_forward 19 / chain_ff_wiring 27 / virtual_real_hz 13 / affine_chain_ff 46 / build_tick_switch 25。

### 实测（真实显著提速）

- **`_tmp_dirperf.gd`（114 LED + MCU 活跃链，300 拍，交替 off/on/on/off 消序效应）**：
  - `dir_high+dir_low`：**off_avg=3436.8µs → on_avg=1173.2µs = −65.9%（约 3×）**。
  - **total beat：6000 → 3706µs ≈ −38%**。
  - native changes=45575/300 拍 ≈ 152/拍（活跃链大量推送，原生仍快）。
- **与 P4 IO glue 负结果的根本区别**：方向链是 GDScript 逐 link 重活（函数调用+索引+装箱，数百 link/拍），原生 scan 一次跨语言调用 + C++ 内循环全消；传数据极小（#组×#名×字数）→ marshalling 轻。求值（已原生）不重复搬。故净正且显著。

### 构建 / 灰度 / 回退

- dll 先备份 `_dll_backup/windows/template_debug|release/sw_expr_eval.dll`（旧版含 SWIoBatchGlue 无 SWDirLinkGlue，可回退）；内联 scons（vcvars64 VS18 + python -m SCons + godot-cpp-47）debug+release 均 EXIT=0。构建曾被用户运行中游戏（PID 9376）锁 dll 阻塞，用户停止游戏后 link 成功。
- **默认关**（`dir_native_enabled=false`）：零回归（round8 全绿即默认路径）；开 flag 即享 dir −66% / 总拍 −38%。回退时 `e.dir_sent` 已同步→无缝切回 GDScript。

### 剩余瓶颈 / 下一步

- 方向链原生后，每拍剩余大头 = io 相位逐台记账（`_step_io_ents` p1/p2/p3）+ 活跃链 write 回仍 GDScript（Step A）。可续：①Step B 原生 write（receiver 输入位平面 C++ 写，需 SoA receiver 映射）；②io 相位记账 SoA 原生化。收益上限受 io 相位占比限制。
- 虚拟 100MHz 仍仅闭式/短周期/真仿射诚实可达（非线性链已证不适用）；方向链 SoA 提升的是**实算 Hz**（主场景每拍 −38% ≈ 实算频率 +62%）。

## 改造二十五：异步离散事件仿真 D1——物品级 DES 内核原型 + 对拍（用户授权 m06229，独立内核未接线）

- **动机**：用户 m06218「机器人界面的电路改成异步设计，每个物品的内部电路单独计算，不用全部对齐」→ m06229 选「完整异步离散事件仿真」（知情同意：放宽全局对齐语义、密集链收益有限）。goal-b92d8d2c。设计文档 `docs/异步离散事件仿真重构计划.md`（D0–D4）。
- **关键决策**：物品级 DES，**不做门级**（门级需重写 SWLogicRuntime/SWGateCompiler、丢位平面优势）。物品内部仍复用 `SWCircuitBundle.tick_fast()`（求值+级联+环收敛语义不变），只重写物品**间**调度。
- **新文件**：
  - `circuit/sim/sw_des_item.gd`（SWDesItem:RefCounted）：物品 agent。`setup(b,names)` 把 `last_out` 初值设 **-1 哨兵**（首 clk 沿强制全推，镜像同步首拍 sent=-1）；`apply_clk(level)`=set_input clk+`_eval_diff`（tick_fast→读输出 diff last_out→返变化[[name,v]]）；`apply_input(nm,level)`=**静默 tick 不传播**（输入变化引起的输出改变等下一 clk 沿快照才传播，镜像同步「每拍往前一格」移位语义）；`ticks` 计数。
  - `circuit/sim/sw_des_kernel.gd`（SWDesKernel:RefCounted）：事件最小堆按 (t,seq) 排序；`DELTA_CAP=256` 防跨物品反馈环振荡；`add_item/add_link(src,out,dst,in,delay)/schedule/schedule_global_clock(idxs,beats,start)`（每拍 rise=2b/fall=2b+1）；`_propagate`（变化输出→adj 下级输入事件 t+prop_delay+dl，下级输入已==v 跳）；`run_until(t_end)`（同刻 delta_count>DELTA_CAP→overflow 丢弃）；统计 events/overflow/max_delta/pending。
- **对拍门禁取耦合数据通路**（input_west_0/1/2 + output_east_0/1/2）：异步 DES 必须与同步逐位一致。**本地显示寄存器 led_out 不计入**——异步逐台求值时刻与同步「全对齐+flush」不同，锁存相位可差一拍（用户已知情同意放宽对齐，设计文档 §2）。探针定论：beat21 分歧仅在 led_out_0，耦合通路 input_west/output_east 全 24 拍逐位一致。
- **验证**：`test/circuit/test_des_parity.gd` **9/0**（4LED×12拍逐位一致 / 8LED×24拍长链逐位一致 / 空闲链耦合通路一致+无振荡 / 内核无 overflow / 密集链性能观测）。**变异**（`_propagate` 恒 continue 永不传播）→ **5/3**（三条对拍挂），证明门禁钉死耦合正确性。
- **诚实性能（密集活跃链，nled=32 beats=60）**：sync≈1.16s / DES≈1.23s，**ratio≈1.06（DES 略慢 ~6%）**。事件堆调度开销 ≈ 批量记账，密集链每台每拍都变→异步无收益（与事前判断一致）。**空闲跳过在 D1 全局时钟模式未实现**（空闲链 ticks=398≈8×24×2+首推，全局 clk 仍驱动每台每拍）——真正空闲跳过需 D2「物品自时钟/输入驱动」。
- **结论**：D1 概念验证通过——物品级 DES 能精确复现同步耦合通路（短链/长链/空闲），内核稳定无振荡。**但密集主场景（114 LED 活跃链）异步≈中性偏慢，价值在稀疏/混频场景（D2）**。独立内核，未接实体层（默认不影响游戏）。
- **下一步**：D2 物品自时钟/输入驱动（实现空闲跳过+混频，量化稀疏收益）→ D3 集成试点（flag 灰度）→ D4 全量迁移（需用户权衡：密集主场景无收益，迁移工程量大）。

## 改造二十六：异步 DES D2 独立自时钟 + 时钟门控（稀疏收益落地）

- **动机**：D1 全局时钟模式每台每拍都算（空闲链 ticks≈全对齐），异步的「空闲跳过」价值未兑现。D2 让物品按自己的周期自时钟振荡，并对空闲物品做时钟门控（停振），输入事件唤醒——这才是异步相对全对齐的真实收益来源（稀疏/混频场景）。
- **落地**：
  - `circuit/sim/sw_des_item.gd` 加字段：`clock_period`（0=全局时钟驱动，>0=自时钟周期）/`idle_streak`/`gated`/`gate_threshold=4`/`_rise_changed`。
  - `circuit/sim/sw_des_kernel.gd`：新 `start_clock(idx,period,start)`（设周期+排首上升沿，之后自续）；`run_until` 事件处理——上升沿 `apply_clk(1)`+记 `_rise_changed`+排本拍下降沿(t+P/2)；下降沿 `apply_clk(0)`+整拍空闲判定（两沿均无输出变化→`idle_streak++`否则清 0）→`≥gate_threshold` 则 `gated=true` 停振，否则排下一上升沿；输入事件命中被门控物品→唤醒（`gated=false`+排上升沿 t+1）。**仅 `clock_period>0` 自时钟物品介入；全局时钟物品 period=0 完全不介入（D1 路径不变）**。
- **验证**：`test/circuit/test_des_sparse.gd` **6/0**（场景 1MCU+2 活跃 LED 链+20 远隔空闲 LED，每台自时钟 period2）：①自时钟 DES 活跃链 vs 同步 40 拍耦合通路逐位一致；②门控收益 `gated_ticks=795 < ungated=1985`、`795 < 全对齐1840`（**省 57%**）、`gated_items=17/23`（17/20 空闲 LED 停振，3 个因 blink 寄存器仍振荡未门控）、overflow=0。**变异**（下降沿 `item.gated=true` 改 `pass` 永不门控）→ **3/3**（门控计数/减算/低于全对齐三断言挂），证明收益断言钉死门控行为。还原后 sparse 6/0 + parity 9/0（D2 不破坏 D1 全局时钟路径）。
- **诚实收益边界**：门控收益**只在稀疏场景**（大量物品输入恒定达稳态）。密集活跃链每台每拍都变→永不门控→无收益（D1 已证 ratio≈1.06）。混频（不同 clock_period）慢物品按自己周期算、不被最快物品拖着每拍算，是另一收益维度（本测试 period 统一为 2 未单独量化混频，留 D3 集成时观测）。
- **结论**：D2 兑现异步核心收益——稀疏场景门控省 57% 求值。内核仍独立未接实体层（默认不影响游戏）。**用户决定（m06419）：保留内核+同步路径，不做 D3/D4 活循环迁移**——密集主场景 114 LED 异步无收益（ratio≈1.06），半拍→整拍重构风险大；DES 内核作为已验证可选模块留存，稀疏/混频场景将来需要时再启用。异步 DES 重构至此收尾（D0/D1/D2 完成，D3/D4 经用户权衡搁置）。

## 改造二十七：子线程 JIT 仿真 S0+S1（SWCircuitRunner + 46 电路逐拍对拍，未接线）

- **动机**：`docs/子线程JIT电路仿真实施方案.md`。实测瓶颈不在求值（纯电路求值 12 µs/拍 = 0.23%），而在 GDScript 记账（io 相位 1712 µs + 方向链 2876 µs）。落点是「**记账下沉 + 线程解耦**」，JIT 只是下沉后的求值引擎，不是优化项。
- **S0 落地**（`gdext/src/sw_circuit_runner.{h,cpp}`，类 `SWCircuitRunner`）：
  - `start(jit, chunk, gap_us, max_outputs)` 把机器码与会话内存镜像到子线程私有的 `VirtualAlloc` 区，`std::thread` 全速跑 `run(chunk)`；`stop()` = 置位 + `notify_all` + `join`，析构兜底（否则进程退出时 `std::terminate`）。
  - 输出发布：`seq_` 奇数=正在写 / 偶数=稳定；主线程 `get_led_snapshot()` 最多重试 8 次，撕裂时回退上一帧缓存，**首次撕裂退化为不校验 seq 的尽力读**（不能返回空数组，否则调用方 `snap[0]` 越界）。
  - 输入提交：`submit_inputs()` 只写非活跃那份（带 `in_dirty_` 标记），子线程在每个 chunk 开头才翻转 `in_active_` —— 主线程永远不写子线程正在读的内存。
  - 另提供 `step_main(n)`（主线程同步推进，无子线程）与 `freeze_state()`（状态镜像）。
- **S1 落地**（JIT 语义与 `SWSignalEvalCPU` 逐拍对齐，`gdext/src/sw_circuit_jit.cpp`）：
  - **`qhist` 区（2×reg_count）**：生产引擎 slot 表是 cur/prev 每拍 swap、寄存器锁存只写「当前」那块，所以 `_run_gates` 读到的 `cur[q]` 是**两拍前**的 Q。JIT 只有一块 slot 区，必须显式维护两份历史、按相位号选；否则 Q 翻转后下一拍下游立即跟着翻（实测 led 从第 3 相位起 229 个 slot 分叉）。
  - **`lclk` 区（reg_count）**：CPU 的 `reg_state[i*2+1]` 记的是**锁存那一刻**的 clk（重算之前），不是相位末快照。若拿 `prev[c]` 代替，`q_changed` 触发的组合重算会改写 clk 网（mcu 的 slot0 是反馈时钟 `!Q2`），下一个相位多出/少掉一个上升沿 —— mcu 从第 2 拍起分叉。
  - **偏移铁律**：`st_lclk`/`st_qhist` 都是**相对 buf 的偏移**，而 `FSTAT = FG + st_stat`。在 `FSTAT` 上再叠这两者会越界踩 inp/out/param（踩了两次，第二次表现为首个电路 AV 崩溃 `rip_off=10123 fault=region+0x4132`）。
  - **`odata == 0` 放开**：存档里常见「无输出端口」的中间电路。out 区永远留 `odata+8` 字节（`d_param = d_out + odata + 8`），odata=0 仍有 8 字节余量，不该当编译错误——否则 46 个电路里有 11 个被拦在门外（`JIT compile err=47`）。
- **验证**：
  - `test/circuit/test_jit_parity.gd`（GUT，**2 用例 / 7 断言 / 3.5 s**）：遍历 `test/data/saves/` 全部 **18 个 .swcir / 46 个电路**，每个跑 **32 拍**逐 slot + 输出对拍 `SWSignalEvalCPU`，**零差异**；另一条守 `run(n)` 与 `run_phases(2n)` 两条推进路径等价。护栏 `checked > 40`，样本掉出去会直接报红。
  - 一次性探针（收尾已删）：同一批 46 个电路跑 **64 拍 + 每 4 拍抖动非时钟输入**，**46/46 PASS**；mcu 单电路 64 相位逐相位 `diffs=0`。
  - `test/circuit/manual_sw_circuit_runner.gd`（手动 `-s` 跑，**38 项断言 0 fail**）：100 万拍 182.6 ms → **547 万拍/秒**（120 门/3 寄存器/1 计数器，chunk=1000）；主线程读快照 **0.533 µs/次**（375 万次读，无撕裂、无空数组）；`stop()` 幂等、停后不再推进。
  - **任意切片等价**：`run(999)+run(1)`、`run(7)+run(1)+run(992)`、`run(3)×4+run(988)` 与 `1000×run(1)` 全 state 零差异 —— lclk 修好后 **S0 时期「中间刀必须偶数」的硬约束已解除**（旧结论作废）。
- **诚实收益边界**：S0/S1 只证明「JIT 求值 + 寄存器沿语义与 GDScript 逐拍零差异」。**io 相位记账与方向链记账仍在 GDScript**（S2/S3 未做），且未接任何实体层——当前对游戏频率**零影响**。1000 门以上带寄存器的电路仍受 0.5 ns/门取指带宽限制（方案 §2.1），本阶段不承诺提速。
- **回退**：`SWCircuitRunner` 是独立新类，未接线、无开关，不 new 即完全回到原路径。

## 改造二十八：子线程 JIT 仿真 S2——io 相位记账下沉 `tick_beat`（默认关灰度）

- **动机**：S0/S1 只把求值搬进原生，io 相位记账（p1 逐台写 clk + 组求值 / p2 逐台读输出刷色 / io_low 落低再求值）仍是 GDScript 逐台循环。方案 §6 给 S2 定的验收是「88 台每拍 ≤ 12 µs 求值 + 记账，整体不再有 GDScript 逐台」。
- **落地**：
  - **C++（`gdext/src/sw_io_batch_glue.{h,cpp}`）**：新增 `tick_beat(args)` —— 一次跨语言调用完成「写 clk（任意 bit，`bit>>6` 选字）→ 全组求值（级联≤12 / 环收敛≤6）→ 读 `data_out` + `led_out_0..2`」。核心的 `_tick_all(...)`（求值 + 收敛）与 `_collect_planes(...)`（9×subs 平面校验 + ptrw detach）从 `tick_group` 抽出，**两条入口语义只有一份**。返回 `[ok, ret(2n), 9*subs 平面]`；校验全在写平面之前完成，失败时平面没被动过，回退安全。
  - **GDScript（`circuit/sim/sw_io_batch.gd`）**：`tick_beat(bits, leds, clk)` 包装 + `beat_ready()` 预检 + `_ensure_beat_names()`（名字→平面基底表，按 `gen` 失效）。名字序 0=clk(输入) 1=data_out 2..4=led_out_0..2。顺带修掉既有缺陷：`setup()` 漏清 `_in_flat`/`_out_flat`/`gen`，同组重新 setup 后会拿旧槽位下标写新平面。
  - **实体层（`entity/sw_entity_layer_system.gd`）**：`io_beat_native_enabled`（默认 false）灰度；`_io_beat_build()` 按 `_dir_gen` 缓存台→组拓扑（含 `beat_ready()` 预检）；`_io_beat_p1p2()`（逐组 tick_beat → 逐台回写 data_out/颜色/beat_ticks/trace）；`_io_beat_low()`（clk=0 + 求值）。**p3（推右邻 led_in）留在 GDScript**，从 `_step_io_ents` 抽成 `_io_push_ledin()` 供两条路径共用——它读实体层 `_occupied` 拓扑、且必须等**所有组**算完才能推。
- **为什么只下沉 p1+p2**：逐组「写 clk + 求值」安全的前提是「组间没有输出→输入连接」（不同模板互不接线）；p3 的 din 来自 `_occupied.get(左邻)`，是实体层拓扑，搬进 C++ 需要把占格表也镜像过去。
- **验证**：`test/circuit/test_io_beat_native.gd` **4 用例 / 39 断言 / 0 fail**：类与 `tick_beat` 存在；原生**真 engaged**（`perf_io_beat_native > 0`，防对拍空转）；4 台 24 拍逐拍对拍 `data_out`/`input_west_*`/`led_out_*`/`led_color`/`beat_ticks`；**72 台跨 64 位字边界**（bit 64..71 落第二字）8 拍对拍。回归 `io_batch_parity,io_cascade_batch,io_refresh_event,io_native_glue,io_clock_hz,io_dir_port,io_fast_forward,io_custom_name,io_port_order,robot_led_mcu,circuit_led,des_parity,des_sparse` 全 PASS（顺带修掉 `test_robot_led_mcu.gd` 里过时的 `version == 3` 断言，实际已是 4）。
- **实测（headless，合成 1 MCU + n LED，µs/拍，300 拍均值）**：

| 规模 | 配置 | 整拍 total | io_high | io_low | p1 | p2 | p3 |
|---|---|---|---|---|---|---|---|
| 60 LED | 线上默认 | 2586.1 | 567.8 | 286.0 | 271.9 | 188.2 | 102.8 |
| 60 LED | 原生整拍 | 1695.7 | 184.4 | 54.4 | 57.0 | 36.7 | 87.0 |
| 60 LED | 原生整拍+方向原生 | **555.7** | 169.4 | 46.3 | 49.3 | 35.0 | 82.2 |
| 40 LED | 线上默认 | 1410.8 | 316.6 | 157.0 | 155.9 | 104.7 | 53.4 |
| 40 LED | 原生整拍+方向原生 | **494.0** | 146.5 | 50.6 | 53.6 | 27.6 | 62.2 |
| 10 LED | 线上默认 | 582.1 | 143.9 | 79.9 | 81.2 | 40.6 | 18.7 |
| 10 LED | 原生整拍+方向原生 | **233.5** | 69.8 | 41.5 | 43.9 | 8.3 | 15.0 |

  - **io 记账（io_high + io_low）**：60 LED **853.8 → 215.7 µs/拍（−75%）**；40 LED 473.6 → 197.1（−58%）；10 LED 223.8 → 115.2（−49%）。其中 p1 −82% / p2 −81% / io_low −84%（60 LED）。
  - **整拍**：60 LED **−78.5%**、40 LED −65.0%、10 LED −59.9%（均为「原生整拍 + 原生方向链」叠加 vs 线上默认）。
  - **固定开销拆分**（一次性探针，收尾已删；每次 `tick_beat` 调用）：MCU 组（3 子电路/slots=2）拼装 6.1 + C++ 调用 6.8 + 平面回写 11.4 = 24.3 µs；LED 组（1 子电路/**slots=1012**）拼装 3.9 + 调用 10.4 + 回写 5.2 = 19.5 µs。**每拍 2 次调用 ≈ 88 µs 固定成本**，其中 GDScript 侧拼装+回写 ~42 µs、C++ 侧（含 9×1012 平面 `ptrw` 的 COW 拷贝）~34 µs，纯求值只占小头。
- **诚实收益边界**：**方案 §6 给 S2 定的「88 台每拍 ≤ 12 µs」没有达成**——60 LED 时 io 记账仍有 216 µs。差距是结构性的，三块都在 GDScript 侧：
  1. **p3 推右邻（82 µs @60LED，现为 io 内最大单项）**：依赖实体层 `_occupied` 拓扑和每台的 `data_out`，且跨组必须等所有组算完；
  2. **逐台回写实体（35 µs）**：`data_out`/`led_color`/`beat_ticks`/trace 是 per-entity 的 GDScript 状态，60 台 × ~7 次属性读写；
  3. **每次调用的拼装 + COW（~88 µs/拍，与台数几乎无关）**：9×subs 张平面每次都要 GDScript 建数组、C++ `ptrw` 又要 COW 一份（LED 模板 slots=1012 → 9×8 KB/次）。
  要到 12 µs 量级需要把**平面所有权移进 C++**（setup 时绑一次、之后只报变化位）并把**实体镜像 + 左邻下标表**也下沉（即 S2' 与 S3 合并做）；本轮不做，因为那要求占格表与实体状态双份镜像，风险量级远大于本轮。
- **S2' 第一步（平面搬运集中化）**：九张平面原来在 `SWIoBatch` 里逐个 `bb.buf = out[...]` 搬（从外部访问是动态属性查表）。改为 `SWBitBatch.append_planes(planes, steadies, idx)` / `take_planes(out, base)` 两个类内方法：类内属性已带类型，是静态访问；`tick()` 与 `tick_beat()` 两条路径共用。`planes` 也改成先 `resize(9*批次)` 再按下标写，省掉 18 次 `append` 扩容。
  - **效果**（60 LED，原生整拍+方向原生叠加）：io 记账 **215.7 → 188.1 µs/拍**（−13%），其中 p1 49.3 → 41.2、io_low 46.3 → 37.6；整拍 **555.7 → 488.9 µs/拍（vs 线上默认 1933.5，−74.7%）**。40 LED 整拍 494.0 → 380.9（−22.9%）、io 197.1 → 150.9；10 LED io 115.2 → 99.0。固定开销从 ~88 降到 ~66 µs/拍。
  - 对拍不变量：`io_beat_native` 4 用例 39 断言 + `io_native_glue` 4 用例 62 断言 + `io_batch_parity` 3 用例 8 断言 全 PASS。
  - **完整平面所有权转移（`glue.bind_planes` 一次、之后不带平面）经评估不做**：GDScript 侧的位读写（`set_input` / `output_level` / p3 / 方向链写回）都是直接的 PackedArray 下标访问，若平面只在 C++ 手里，每次访问都变成了跨语言调用，反而变慢。真正可行的是把**整个拍**（p1+p2+p3+方向链写回 + 脏集合）连同实体镜像一起下沉——即“实体镜像下沉”，量级等同重写一套 io 引擎，另立阶段做。
- **测量噪声提示**：合成场景单次跑 300 拍，偶发档位会被机器负载抬高（本轮见过 60LED combo 整体翻倍、10LED beat 整体翻倍，重跑即恢复正常）；对比结论只看同一次运行内的相对关系，别拿不同次的绝对值抿。

- **回退**：`io_beat_native_enabled = false`（默认）即完全回到逐台路径，两条路径不混跑（混跑会让环电路多求一次值）。`SWIoBatch.tick()` 的原生路径（`io_native_glue_enabled`）不受影响。
- **工具修正**：`test_perf_profile_scene.gd` 的 `test_profile_gather_scaling` 原先用 `_has_scene()`（要求 `_robot_scene.json`）当门槛，沙箱模式下永远跳过、测不出数；改为只要求 led/mcu 两个电路包的 `_has_circuits()`，并新增 `combo`（原生整拍 + 原生方向链）一列。

---

## 改造二十九：子线程 JIT S3——方向链写回塌成一次类内调用（默认关灰度）

**背景（为什么 S3 不能接着用 S2 的招）**

改造二十四已把方向链的「读发送方输出位 + 与上次推值比对 + 收集变更」下沉进 `SWDirLinkGlue::scan`（C++ 持久 SoA，sent 缓存也在 C++ 里）。但 C++ 只负责**扫**，写回仍旧是 GDScript 逐 link 四步：

```
before = read_input_level(o, nm)      # is_instance_valid + bundle 取属性 + has_method("input_level") 反射
_write_dir_in(o, nm, lv)              # batch_grp 分支 + has_method("set_input") + set_input（_lvl 两次字典操作 + 平面位写）
sent[idx] = [lv, o.get_instance_id()]  # 每 link 一个新 Array
if read_input_level(o, nm) != before: _mark_io_dirty(o)
```

**先量再改**：写临时探针把 `_step_dir_links_native` 拆成 collect / scan / write 三段（`io_perf_split` 开时计时，计数器 `perf_dir_collect_us / perf_dir_scan_us / perf_dir_write_us` 留在代码里作诊断）。60 LED 合成场景、300 拍均值：

| 段 | 耗时 | 说明 |
|---|---|---|
| collect（收集发送方整字） | 31.5 µs/拍 | 每相位 6 个（组×输出名）键，`output_words` 每键新分配一张数组 |
| scan（C++ 抽位比对） | 3.2 µs/拍 | 已下沉，占比可忽 |
| **write（逐 link 写回）** | **164~188 µs/拍** | 每相位只有 10 条 link 真变 → **单条 ~9.4 µs** |

结论很直白：扫描已经不在 GDScript 了，**剩下的全在写回的四步反射与装箱里**（其中 `read_input_level` 1.4 / `_write_dir_in` 2.4 / `_mark_io_dirty` 0.8 / `sent` 分配 ~1，探针 `sys.call` 加点虚高）。

**落地**

1. **`SWIoSlot.push_input_raw(name, level) -> bool`**：把「写前读 → 写 → 写后读」塌成一次类内调用，同时返回「电平真变没变」。语义与 `read_input_level` 前后比对逐位一致：
   - 没写过的口，调用方眼里的现值是 0（`changed = (not has and v != 0) or (has and _lvl[name] != v)`）；
   - `_lvl` 缺名且 `v == 0` 时**仍写平面**但报「没变」——保留 `_seed_bit` 种子电平归一化（`set_input` 注释里那条坑）。
2. **写回拆快/慢两径**：`_dir_link_meta` 追加第 6 项 `io_slot`；收发双方都是批量 IO 台（`batch_grp == null and bundle == io_slot`）走 `push_input_raw`，机器人方向口等非批量台仍走原 `read_input_level + _write_dir_in` 逐位写法。
3. **collect 内联**：`_collect_dir_sender_words` 不再每键调 `output_words`（新分配 + `int()` 装箱），直接「按字 OR 各子电路段」写进成员缓冲 `_dir_words`（字数不变时零分配，建台/拆台才 `resize`）。
4. **不再回写 `e.dir_sent` 镜像**：C++ 侧才是权威 sent（`scan` 乐观更新）。GDScript 这份保持陈旧最多导致**多推一次同值**（`push_input_raw` / `set_input` 内部早退）。但「陈旧镜像恰好等于当前输出值、而接收方手里不是那个值」会漏推，所以切回逐 link 路径时由 `_dir_native_was_on` 一次性清空 `e.dir_sent`（`_dir_sent_of` 重建 `[-1, 0]` → 首推必写）。

**实测**（60 LED 合成一排 1 MCU + 60 LED，300 拍均值）

| 项 | S3 前 | S3 后 |
|---|---|---|
| 单条变更 link 写回 | ~9.4 µs | **~3.6 µs** |
| dir 两相位合计（探针，同口径） | ~200 µs/拍 | **~100 µs/拍（−50%）** |
| 　其中 write | 164~188 | **72** |
| 　其中 collect | 31.5 | **25.5** |
| 　其中 scan | 3.2 | 3.1 |

正式 profile（`test_profile_gather_scaling`，同一次运行内对比，µs/拍）：

| 场景 | dir_high+dir_low | 整拍合计 |
|---|---|---|
| 60 LED 默认（逐 link） | 1110.2 | 1777.7 |
| **60 LED 方向原生（S3 后）** | **104.4** | **759.9** |
| 60 LED combo（方向原生 + 原生整拍） | 106.9 | **360.7（vs 同 run 默认 −79.7%）** |
| 40 LED 默认 → S3 后 | 755.2 → 81.9 | 1233.0 → 294.0（combo） |
| 10 LED 默认 → S3 后 | 224.4 → 45.8 | 423.1 → 177.9（combo） |

> S3 之前的原生 dir 数字（改造二十四实测，60LED 两相 209.9）来自另一次运行，跨 run 绝对值不可比（噪音可达 ±50%），所以「S3 前 → 后」只用上面探针那组同口径数据。

**剩余结构（60 LED combo，dir 107 µs/拍）**：write 72（20 条变更 × ~3.6）/ collect 25.5 / scan 3.1 / 派发与守卫少许。

**为什么不继续把写回沉进 C++**：写回需要平面，而平面一旦跨语言传就得 `ptrw` detach + 9×subs 张打包/解包（S2 实测 ~16 µs/相位 = 32 µs/拍），换掉 72 µs 的写回只净赚 ~40 µs，还把「平面身份」搅进第三处（`tick` / `tick_beat` / dir）。真正的解仍是**整拍 + 实体镜像一起下沉**，与 S2' 的结论一致。

**回退**：`dir_native_enabled = false`（默认）→ 完全回逐 link 路径；两路径切换时自动清 sent 镜像，不会漏推。

**对拍/回归**：`dir_event_driven / dir_gather / dir_multi_bit / dir_native_glue / dir_wire`（其中 `test_dir_native_glue` 直接比对原生与逐 link 两条路径的逐位结果）+ `io_*` 10 个 + `robot_led_mcu / des_parity / des_sparse / jit_parity / gdext_smoke`，共 **20 个文件 773 断言全 PASS**。

---

## 改造三十：整拍 + 实体镜像一起下沉（S2'+S3 合并，默认关灰度）

**动机**

改造二十八（S2）和改造二十九（S3）各自收尾时给出了同一个结论：剩下的成本不是求值，也不是某一段记账，而是**记账的跨语言层数**。到 S3 为止，一相位仍是 3~4 次跨语言调用 + 3 次平面搬运（`tick_beat` 一次、dir 扫描一次、flush 一次），每次都要把 9×subs 张平面搬进搬出；而方向链写回、p3 推格、脏台补算又都要逐台回 GDScript 摸实体字段。单点再优化都只剩几十 µs，因为「每次跨语言 = 一次平面打包/解包 + COW」。

所以本轮做的是**把一相位的六件事收成一次调用**，并把实体镜像一起搬进 C++：

```
① 全台写 clk（高=1 / 低=0）
② 逐组整拍求值（复用 SWIoBatchGlue 的 _tick_all：级联 / 环收敛）
③ 读输出（data_out 全部台 / 颜色只 LED 台；低相位不读）
④ 方向链推送（发送方输出段 → 接收方输入段，含 sent 比对与 _lvl 语义）
⑤ p3 推格（本台 led_in ← 左邻本相位 data_out，仅高相位）
⑥ 脏组回算一次 + 脏台补色
```

**落地**

- **C++（新增 `gdext/src/sw_beat_glue.{h,cpp}`，类 `SWBeatGlue`）**：`setup(tables)` 收 19 项扁平表 —— 组→胶水、组→子电路段、子电路字数/槽数/寄存器数、台→组/位号/是否 LED、每台 6 条名字段（0=clk 1=data_out 2..4=led_out_0..2 5=led_in）的 `[sub,base]` 段、方向链收发段与 sent id、每台左邻台号、`_lvl`/`dlvl` 初值。`beat([planes, steadies, clk, high])` 一次跑完六件事，返回 `[ok, planes, colors, douts, dirty, lvl_ent, lvl_link]`。
- **复用而非重写**：`SWIoBatchGlue` 加内部非绑定接口 `sub_count() / slot_count_at() / reg_count_at() / tick_naked()`，`SWBeatGlue` 按组切裸指针（`p64.data() + b0*6`、`p8.data() + b0*3`）调同一份 `_tick_all`。**求值语义只有一份实现**（`tick_group` / `tick_beat` / `beat` 三条入口共用），不会出现两条求值路径漂移。
- **段读写口径**：`_seg_read/_seg_write` 按 `[sub, base]` 段操作，边界 `subslots[s]*subw[s]`，与 `read_level`/`write_level` 同语义（段内任一为 1 即 1；段内每个 `(sub,base)` 都写）。
- **GDScript（`entity/sw_entity_layer_system.gd`）**：新增 `_io_full_prepare()`（按 `_dir_gen` + 每组 `gen` 缓存建表，只用每台自己的 `SWIoSlot.input_seg/output_seg`，与 `set_input`/`output_level` 同一份缓存，所以「名字→平面段」天然没有第二套解析）、`_io_beat_full(high)`、`_io_full_sync_back()`、`_io_full_gens_valid()`；`_step_io_ents`/`_step_io_low` 头部接入，`_step_dir_links`/`_flush_io_dirty` 顶部用 `_io_full_phase_done` 短路（否则每相位还白扫一次 dir）。
- **`SWIoSlot.input_seg/output_seg`**：暴露与 `set_input`/`output_level` 同源的段（复用 `_in_fl`/`_out_fl` 缓存，零额外开销）。

**语义等价前提（不满足就整拍不可用，回退逐台，绝不混跑）**

1. 所有数据链台都是批量 IO 台（`io_slot == bundle == io_batch`）；
2. 所有方向 link 的收发双方也是批量 IO 台；
3. 方向 link 的接收端口名与 p3 写的 `led_in` 不重叠（各写各的口，`_lvl` 镜像才能一套对应一口）。

任一条破 → `_io_full_prepare()` 返回 false → 该代次整拍关闭。为什么必须守这三条：`cascade`/环电路的**求值次数**必须与逐台路径逐相位一致，多标一个脏就多求值一次，环电路会往前多推一步。

**本轮踩到的真坑（唯一的失败根因）**

首轮对拍 5 个用例全部「第 0 拍就不一致」，现象是「开整拍」侧所有输入口电平读出来全 0，而输出/颜色/拍数全部一致。根因不是求值、不是方向链，而是 **`SWIoSlot._lvl` 这份语义镜像在整拍期间没人维护**：

- `read_input_level()` / 时序图的输入轨（批量台 `batch_grp == null` 时走 `bundle.input_level`）都读 `_lvl`，不是读平面；
- 整拍期间 GDScript 完全没碰 `_lvl`，于是所有「调用方视角的输入电平」都是 0。

修法是**只回灌差额**（`lvl_ent` / `lvl_link`）：C++ 里所有改 `ent_lvl`/`dlvl` 的点走 `set_ent_lvl`/`set_link_lvl`，把 `(ent*6+k, v)` / `(link, v)` 记下来；clk 因每相位必变且 GD 侧可能因切回/再切回而陈旧，无条件记。GDScript 逐条写回 `slot._lvl`。全部回灌（n*6 次字典写）会把省下的记账成本又花回去，所以只走差额。

**建表成本与两段式拆分（本轮第二个真坑）**

整拍表原本按 `_dir_gen` 一次建全（台→组/位号 + 名字段 + 方向链 + 左邻）。但 `_dir_gen` 在**移动/推箱**时也递增 —— 机器人每走一格就重建一次整表。临时探针实测（1 MCU + 60 LED = 61 台 / 180 条 link）：**整表 1586 µs/次**，10 台机器人同时走就是 16 ms/拍，省下的记账成本全还回去了。

拆成两段，各自缓存（失败结论也按代次缓存，语义前提破了不会每相位重试建表）：

| 半边 | 内容 | 失效条件 | 实测 |
|---|---|---|---|
| 静态半 | 组/子电路字数、台→组/位号、每台 6 条名字→平面段、`_lvl` 初值 | 实体集合代次（换绑电路 / 增删实体） | ~660 µs |
| 动态半 | 方向链收发段 + `dlvl` 初值、p3 左邻 | `_dir_gen`（移动 / 推箱 / 换绑 / 增删） | ~910 µs |

- 静态半靠新增的 `_io_full_ent_gen` 判失效：只在 `_on_bundle_changed` / `_spawn_entity` / `remove_entity` 递增，**移动不递增**；再加每组 `gen` 校验（组扩容重排位号）。
- 动态半走 C++ 新增的 `update_links(tables)`（复用 `setup` 的 [8..17] 那段装载代码），全套校验通过才 `swap`，失败时旧表不动、调用方整相位回退逐台；`sent`/`dlvl` 随新表重置 —— 与默认 `dir_gather` 路径每次 `_dir_gen` 变化重置 `_g_sent_val` 同口径。
- 对照：默认 `dir_gather` 路径每次移动重建自己的 link 表实测 **1117~1997 µs**。所以「移动时重建方向链表」是方向链系统共有的成本，不是整拍新增的一层；本轮只保证整拍不再额外背上静态半。（再往下要把方向链改成按实体失效 + 增量拼接，属于另一个改造。）
- 副作用：C++ `setup` 的 `[17] dlvl_init` / `[18] lvl_init` 顺序相对初版互换（`update_links` 复用同一段装载的必然结果），GDScript 按 `setup(_io_full_static + links + [_io_full_read_lvl0()])` 拼。`lvl0` 不在静态半里提前抬，而是 **setup 那一刻现抬** —— 静态半可能先建成而 glue 因方向链不可用而没建，期间走逐台路径、`_lvl` 一直在变，提前抬的初值会陈旧。

**实测**（headless，合成一排 1 MCU + n LED，300 拍均值，同一次运行内对比，µs/拍）

| 规模 | 线上默认 | combo（方向原生 + 原生整拍） | **beat_full（整拍+镜像全下沉）** | vs 默认 | vs combo |
|---|---|---|---|---|---|
| 10 LED | 410.3 | 175.3 | **96.9** | **−76.4%** | −44.8% |
| 40 LED | 1223.8 | 287.0 | **182.8** | **−85.1%** | −36.3% |
| 60 LED | 1756.5 | 355.0 | **241.9** | **−86.2%** | −31.9% |

- 60 LED 时 `combo` 的 dir 两相位 103.1 µs/拍、flush + 逐台回写若干，`beat_full` 里这些全部收进 `io_high`(123.2) + `io_low`(116.3)，`dir_*` 只剩 0.6+0.6（短路判定的成本）。
- 顺手修掉一个白搬：低相位原本也「读全部台 data_out + 颜色」，但低相位既不跑 p3 也不用全量颜色（只有脏台补色）。加 `if (high)` 后 `io_low` 的这部分消失。

**诚实边界（离方案 §6 的 12 µs 还很远）**

60 LED 仍有 242 µs/拍，剩余结构：

1. **平面搬运与 COW**：LED 模板 `slots=1012` → 9 张 × 1012 × 8 B = 73 KB/相位，`append_planes` 拷一次、C++ `ptrw` COW 一次、`take_planes` 拷一次 ≈ 220 KB memcpy/相位。**这是现在最大的一项，且与台数无关。**
2. **p3 推格的每台成本**：`ent_read` × 1 + `mark_dirty`，60 台；原来 GDScript 里是 70 µs，现在在 C++ 里但仍是 O(n)。
3. **实体字段回写**：`led_color`/`data_out`/`beat_ticks`/`trace` 是 per-entity 的 GDScript 状态，60 台 × ~6 次属性读写 + 脏台样本重写。

要再往下走只能**把平面所有权真正移进 C++**（setup 时绑一次、之后只报变化位），但那会让 GDScript 侧的位读写（`set_input` / `output_level` / 机器人批处理）全部变成跨语言调用 —— 改造二十八已经验证过这条更慢。**所以本轮的边界就是「每相位一次平面进出」，再往下是另一套引擎（子线程 runner 那条线）。**

**对拍/回归**

- 新增 `test/circuit/test_beat_full.gd`（**8 用例 / 17 断言**）：类已注册；整拍**真 engaged**（`_io_full_ok` + `is_ready` + `perf_io_beat_native == 2`，防对拍空转）；小链（words=1）/ 多字组（88 LED，位号 ≥64）/ 稳态（无 MCU，纯 p3 推格）/ 两组（跨组方向链）各自 24 拍逐拍零差异（比对 `input_west_*` / `led_out_*` / `data_out` / `led_color` / `beat_ticks` / `_io_dirty` 长度）；半途关整拍（整拍→逐台）验证 `_lvl` 镜像回灌；**半途增删实体**验证静态半重建 + `update_links` 增量换方向链表/左邻后仍逐拍一致。
- 回归：`dir_event_driven / dir_gather / dir_multi_bit / dir_native_glue / dir_wire`（5 文件 20 用例 57 断言）+ `io_batch_parity / io_beat_native / io_native_glue / io_cascade_batch / io_dir_port / io_custom_name / io_clock_hz / io_fast_forward / io_port_order / io_name_panel / io_refresh_event / ext_io_port`（12 文件 90 用例）+ `robot_led_mcu / robot_beat_parity`，**全部 PASS**。

**回退**：`io_beat_full_enabled = false`（默认）→ 完全回 `_step_io_ents` + `_step_dir_links` + `_flush_io_dirty` 的逐台路径。切换时不混跑：`_io_full_was_on` 为真时先 `_io_full_sync_back()` 用 `dump_lvl()` 把 C++ 的 `_lvl` 全量灌回各 slot 并作废整拍表，再走逐台；否则逐台路径会拿陈旧电平做早退（漏推一拍 / 多标脏）。

**工具**：`test_perf_profile_scene.gd` 的 `test_profile_gather_scaling` 新增 `beat_full` 一档（`_measure_row` 支持 `beat_full` 配置），输出「vs 默认 / vs combo」两列百分比，同时把 `beat_full` 纳入 `_tmp_perf_gather_scaling.json`。

## 改造三十一：clk 上限提到 100MHz + 实际刷新率读数

### 动机

用户要求：电路界面的 clk 上限改到 100MHz；面板要显示实际刷新率；clk 读数被滑动条盖住（看不清）。

### 架构变更

- **上限同步到 100MHz**：`SWBuildLayerSystem.CLOCK_MAX_HZ` 与面板 `CLOCK_HZ_MAX` 都是 `100000000.0`。
  机器人场景本来就有快进（入环查表跳拍）+ 前馈钳制，拉到 100MHz 时实际速率由节拍器自适应；
  电路场景新增下面那道单帧预算。
- **电路场景单帧预算**（`CLOCK_FRAME_BUDGET_USEC = 8000`、`CLOCK_FIRST_CYCLES = 256`）：
  `run_ticks` 内部是逐拍循环（无稳态折叠），100MHz 一次要 333 万拍，不钳住一次就能把整帧甚至几秒吃完。
  `tick()` 里按实测单拍成本（`_us_per_cycle` 滑动平均）把本次拍数压进预算，差额直接丢（不攒着补）；
  还没测过成本时用 256 封顶，避免「改完电路第一拍」尖峰。≤30Hz 的单拍路径完全不受影响。
- **实测刷新率**：建筑层在 `tick()` 里按 0.5s 墙钟窗口结算 `get_actual_hz()`（完整 clk 周期/秒）：
  记账只认 `SWCircuitControl.dbg_clk_phases`——「被时钟驱动（clk_slot>=0）」的电路本次真正推进的
  相位数（批量 `cycles` 个周期 = 2×cycles 相位，单拍 = 1 相位）；级联复跑（`_settle_register_cascade`
  的补算）不计。结算放在所有早退之前，停拍/暂停后读数能掉回 0。
- **面板「实际刷新率」行**：原来只属于机器人场景（CAT_ENTITY，电路界面收起）。
  现在两侧都有读数：机器人读节拍器（虚拟/实算双口径）、电路读建筑层；只有**分屏的电路半边**仍收起
  （由机器人节拍驱动，自己没有时钟，与 clk 滑条同一口径）。低于设定值 5% 以上标 `限速 ×N`。
- **clk 标签定宽不再裁字**：原来写死 92px + `clip_text`，装不下「clk 100.00 MHz」，
  文字被裁掉半截、看起来像被滑块盖住。改为按主题字体实测 `"clk 000.00 MHz"` 宽度 + 10px。

### 验收

- `test_clock_hz`：上限改 100MHz（`get_cycles_per_step()=3333333`）、`_clamp_cycles` 必须把 333 万拍钳小、
  单拍路径不被钳、`test_actual_hz_window_settles`（300 相位 / 0.5s → 300Hz）全过。
- **clk 读数宽度守卫**：新增 `test_clock_hz_label_wide_enough_for_100mhz`——滑条拉到顶后，
  「clk 100.00 MHz」所需像素宽必须 ≤ 标签实际宽度（`clip_text` 超宽就直接裁，这条直接钉用户看到的现象）。
  **变异验证**：把定宽改回 `Vector2(92,0)` → 该用例失败（6/1）；还原后 7/0。
- `test_perf_monitor_scene_switches`：单独打开的电路界面必须显示实际刷新率；分屏电路半边仍收起（原用例不变）。
- **回归全绿**：`clock_hz`（7 用例 56 断言）、`perf_monitor_scene_switches`（8/31）、`perf_monitor_toggle`（3/14）、
  `io_clock_hz`（4/16）、`build_tick_switch`（3/26）、`perf_profile_scene`（3/17）——共 6 文件 160 断言全过。
- **已知既有失败（与本次无关）**：`test_split_scene` 33 用例 12 失败，全部是调用仓库中不存在的方法
  （`SWSplitScene.get_active_pane/set_active_pane/_collect_entity_outputs`、`SWBuildLayerSystem.apply_output_levels`，
  全仓库 0 匹配）——该测试文件比实现新，属既有失配；本次只改 `tick()` 批量段与面板，未触碰 `step_clock_phase`/
  `phase_steps_total`/`external_clock`（`git diff` 的 4 个 hunk 全在常量区、`_take_cycles` 之后、`tick()` 内），
  且该文件里性能面板断言（292–366 行）全部通过。

### 修复：实际刷新率只剩 15Hz（记账口径 bug）

用户反馈「为什么电路界面最高只能 15Hz」。实测（`计数器` 存档 headless 探针，clk 拉到 100MHz）：
每次推进真实推了 80~207 个完整周期（≈2.5~4.4kHz），但 `_hz_ticks` 只加 1（半个周期）。

**根因**：旧实现用 `dbg_batch_applied`（全局单标志）判断「这次是否批量」。同一 dispatch 里
只要有一条 `clk_slot<0` 的电路（无时钟 / 多时钟，`_expr_advance` 会把它置 false），标志就被覆盖，
于是每次只按半个周期记账 → 读数 = 派发频率（约 32Hz）×0.5 ≈ 15Hz，比真实值低两个数量级。

**修法**：

- `SWCircuitControl` 新增 `dbg_clk_phases`：只累加 `clk_slot>=0` 电路的相位推进
  （批量 2×cycles、单拍 1）；`_eval_backends`/`_expr_advance` 新增 `count_phases` 参数，
  级联复跑与全量重建首轮传 false（那是同一拍的补算，不是新的 clk 周期）。
- 建筑层 `_hz_ticks += dbg_clk_phases`；单拍成本只在 `cycles>1 且 advanced>0` 时测
  （cycles=1 的整次 dispatch 开销不是单拍成本，旧实现会把预算压到 1~2 拍）。
- `CLOCK_FIRST_CYCLES` 4096→256：大电路 86µs/拍时首拍会卡 350ms，现在 ≈20ms。
- 面板限速倍率 ≥100 时取整显示（`限速 ×26942`，不再是 `×26942.1`）。

**修复后探针读数**：15Hz → 3712Hz（headless，`计数器` 存档；每次 120~604 周期）。

- `test_clock_hz` 加断言：批量 100 周期必须记 200 相位（级联复跑不许多记）；
  `_clamp_cycles` 未测过成本时封顶 256。
- **回归全绿**：`clock_hz`（7/58）、`perf_monitor_scene_switches`（8/31）、`perf_monitor_toggle`（3/14）、
  `io_clock_hz`（4/16）、`build_tick_switch`（3/26）、`perf_profile_scene`（3/17）、
  `io_batch_parity`（3/8）、`robot_led_mcu`（11/127）——共 8 文件 297 断言全过。


## 改造三十二：子线程 JIT 接管电路界面（汇编一直在跑，主线程只读快照）

### 动机

用户要求：「改吧，先改电路界面，让电路界面先跑起来。1.电路生成汇编代码，子线程一直跑这段汇编代码，
主线程在帧刷新时读取元件状态」。改造二十七～三十造好了 SWCircuitJit（编译机器码）与
SWCircuitRunner（子线程 + seq 快照协议），但产品代码 0 引用，电路仍全在主线程同步求值
（且高频档受 CLOCK_FRAME_BUDGET_USEC 与主线程帧率双重限制）。

### 架构

`
SWGateProgram --compile--> SWCircuitJit（x64 机器码 + 状态区）
                                  |
                         SWCircuitRunner（std::thread 一直 run(chunk)，gap 睡眠）
                                  | 每 chunk 末：seq 临界区发布
                                  v
                    状态快照（slot 区 + out 区 + state 区 + lclk 区）
                                  | 主线程每帧 get_state_snapshot()
                                  v
SWJitRunner（GD 封装：compile/start/set_rate/submit/poll/stop）
                                  |
SWCircuitControl._eval_backends（runner 活着 → submit 输入 + poll 快照 → _applyBackendResult）
                                  |
SWBuildLayerSystem.tick（跳 32Hz 闸门、每帧同步节拍、不测单拍成本）
`

### C++ 侧（gdext/src）

- SWCircuitJit 新增 get_state_layout() -> [final_slot_count, slot_count, out_ofs, lclk_ofs, reg_count]
  与 get_reg_slots() -> [q_slot, clk_slot] * reg_count：主线程按这些下标从快照里切出
  「生产 net/comp 槽」与「寄存器 Q / last_clk」，不用再自己猜状态区偏移。
- SWCircuitRunner 新增 set_snapshot_bytes(n) / get_state_snapshot()：
  _publish 在**同一个 seq 临界区**里除 LED 外再拷一份状态区前 n 字节，
  保证主线程读到的一份状态与 LED 属于同一拍（不会出现「灯亮着但槽还没翻」）。
  撕裂重试耗尽时退化为不校验 seq 的尽力读（每字节都是 0/1，最多个别槽慢一帧，绝不返回空数组）。
  缓冲在 start() 里分配，所以必须在 start 之前设置。
- _img_write_inputs 支持 **2n 双份输入**（p_n >= 2*in_n 原样落位；旧的 <2n 调用仍复制两份）：
  生产电路里 clk 是普通输入槽，寄存器靠「低相位 clk=0 / 高相位 clk=1」的输入差异采样，
  无条件复制两份会让 clk 永不翻、Q 永不锁存。_img_alloc 的 in_scratch_ 与 _worker
  的输入拷贝同步改为 2n。

### GDScript 侧

- 新增 circuit/sim/sw_jit_runner.gd（class_name SWJitRunner）：
  setup()（compile → set_snapshot_bytes(state_size) → start(jit, 1, gap, 0)）、
  set_rate(hz)（≤30Hz：chunk=1、gap=1e6/hz 整拍；>30Hz：chunk=hz/30、gap=31250µs）、
  submit(vals)（按 prog.input_slots 序构造 lo/hi 双份，clk 位强制 0/1；值没变就不提交）、
  poll()（切 slot 区 + lclk 区 → {slots, reg_state, cycles}）、is_alive() / stop()。
- SWCircuitControl 接线：_jit_runner_for(circuit, cb) 懒建（失败结论进 _jit_denied，不每拍重试），
  _eval_backends 的 CPU 分支里 runner 活着就 submit → poll → dbg_clk_phases += cycles*2 →
  _applyBackendResult → continue；poll 为空（首个 chunk 未发布）时本拍退回主线程算一次，不断拍。
- **接管条件**（改造三十三扩展）：
  - ① 内置时钟元件 SWBuildComponentCircuitClockSiggen 直驱寄存器（clk_slot >= 0）；
  - ② 外部 clk 输入口（ExtInput）当钟：寄存器由内部逻辑打拍时 clk_slot 为 -1，
    靠 io_name=="clk" 的输入口找下标（mcu1124 就是这种）；clk_slot >= 0 但指向
    外部口时也收（_resolve_clk_slot 两种都认）。
  - 两种时钟源的相位都由 submit 的「lo/hi 双份输入」表达，与主线程逐相位求值等价
    （test_jit_parity 用 bundle 的 "clk" 输入打拍逐 slot 对拍覆盖）。
  - **接管瞬间继承主线程状态**：setup(circuit, prog, clk_idx, seed) 的 seed 带
    {slots, q, lc}，_seed_state 把它打进 JIT 状态区的 slot/prev/lclk/qhist 四段；
    不灌的话 jit.reset_state() 会把寄存器抹成 0，玩家看到灯全灭、计数器从头开始。
- **回退**：_applyBackendResult 检测到 reset 高电平就 _drop_jit_runner + _jit_denied=true
  （镜像里的 Q 改不到，运行器下一拍会把 reset 前的 Q 跑回来，reset 等于没按）。
- **状态回填**：_drop_all_jit_runners() 先用 poll() 把快照写回 expr_vals 与
  expr.set_lock_state(q, lc) 再停线程——否则主线程从「接管前」的旧状态继续，寄存器和灯会跳回去。
- **清理点**：dropCircuits / clear_gpu_backend / clear_cpu_backends / clearAllCircuits /
  _exit_tree（场景切换必须先 join，C++ 析构的 join 是 GC 时机、不可控）。
- SWBuildLayerSystem.tick()：jit_mode = has_jit_runners() 时不再走 32Hz 闸门（每帧 poll 刷新），
  每帧 set_jit_rate(_clock_hz) 同步节拍，_update_cycle_cost 不执行（子线程不占主线程预算，
  eval_dt 只剩回填时间）。时钟元件的 onPressed(true) **照旧翻**：贴图看 curSig，不翻就成了
  「时钟停摆」；求值不靠它（submit 里 clk 位被强制，其它输入不变就不会重复提交）。

### 开关

- SWCircuitControl.jit_runner_enabled 默认 **false**：由电路界面 SWLogicScene._ready 打开。
  机器人场景与测试台（CircuitTestHarness.boot_game）默认走主线程路径——子线程有自己的节拍
  （按存档 clk 频率在后台跑），与「等 N 帧后断言第 N 拍」的用例口径冲突。
- 回退：置 false → 全部运行器回填状态后 stop，完全回旧路径。

### 验收

- 新增 	est/circuit/test_jit_runner_snapshot.gd（3 用例 28 断言）：
  1. 	est_runner_snapshot_matches_sync：46 个样本电路，子线程跑 32 拍后发布的
     **整块状态快照**与「同一张表 + 同一份双份输入」在主线程同步 un(32) 后的 state
     逐字节相等（覆盖输入双份落镜像 / 镜像隔离 / seq 发布三段）；
  2. 	est_production_wrapper_contract：SWJitRunner 的布局解析（slot_count / reg_count /
     reg_q_slots）、节拍换算（1000Hz→chunk33/gap31250，5Hz→chunk1/gap200000）、
     poll 形状与二值性、cycles 单调、stop 后 is_alive()=false；
  3. 	est_logic_scene_runs_circuit_on_worker：真实逻辑场景加载「计数器」存档，
     60 帧内建起运行器，30 帧内相位与 net 翻转都在走（快照真的回填了），
     关掉开关后运行器全部停掉且不再新建。
- **回归全绿**：jit_parity（2/7）、gdext_smoke（3/32）、clock_hz（7/58）、
  uild_tick_switch（3/26）、irtual_real_hz（5/13）、ender_refresh（7/184）、
  mod24_counter（3/65）、egister_cascade（3/8）、egister_reset（5/17）、
  io_clock_hz（4/16）、ig_circuit_clk（1/5）。

### 已知限制

- 显式「一次推进 n 拍」的批量语义（uildSignalsChanged(..., cycles>1)）不作用于被接管的电路：
  它的时间在子线程里走，主线程只读快照。产品上这条路径只有实时 tick 与外部时钟相位，
  离线快进走 SWLogicRuntime/SWGroupFastForward，不受影响。
- reset 命中后本代次不再接管该电路（_jit_denied 缓存），直到电路重建（改线 / 加载存档）。
- 样本存档里没有 ClockSiggen，对拍用例用「第一个输入当拍频源」的退化口径；生产接管的
  真实路径由场景用例（计数器）覆盖。

## 改造三十三：实测刷新率补外部 clk 口 + 接管扩到外部时钟 + 接管不清零

### 用户反馈

电路界面加载 mcu1124 存档，性能面板「实际刷新率」一直显示 `-`。

### 根因

mcu1124（1598 个建筑）的时钟源是 **1 个外部输入口 `io_name=="clk"`**（comp_type=13），
**没有任何内置时钟元件**（comp_type=3 计数为 0）。它的 5 个 1bit 寄存器 clk 全部来自电路
内部逻辑（reg_clk=[1,134,136,195,199]，没有一个是输入槽），所以 _resolve_clk_slot 返回 -1，
_expr_advance 走 `clk_slot < 0` 分支——**只 tick 不记相位**。而 ``_hz_ticks`` 只吃
``dbg_clk_phases``，于是读数恒 0 → ``_actual_hz <= 0.01`` → 面板占位符 `实际刷新率: -`。
这是改造三十一就有的口径漏洞（只统计内置时钟元件），不是本次子线程改造引入的。

### 修复一：外部 clk 口计入实测刷新率（`view/build/sw_build_layer_system.gd`）

- `_drive_io_inputs(now)` 的返回值（本拍真正翻了的 clk 口）同时当相位账：
  `advanced = dbg_clk_phases + io_phase`，`io_phase` 是 io_flipped 里**未被运行器接管**的个数。
- 被运行器接管的电路不重复计：它的 clk 口照旧翻电平（视觉/其它电路要正常），
  但相位已由 runner 的 delta 记进 dbg_clk_phases，再加一次读数就翻倍（用 `is_jit_driven` 过滤）。
- 实测（headless，30Hz 设定）：mcu1124 主线程阶段读数 17~20Hz（两重限流器 16667µs 串联
  抖动丢相位，headless 帧率不稳），子线程接管后 29~32Hz。

### 修复二：子线程 JIT 接管扩大到外部 clk 口

- `SWCircuitControl._find_ext_clk_input(prog)`：按 `io_name=="clk"` 找 ExtInput 在
  `prog.input_slots` 里的下标（只认 clk，detect_res_* 等数据位不碰）。
- `_jit_runner_for`：`clk_slot >= 0` 时接受 ClockSiggen **或** ExtInput；
  `clk_slot < 0` 时退到 `_find_ext_clk_input`（mcu1124 这条）。
- 语义依据：JIT 的相位不靠内部时钟原语，靠 `submit` 的「lo/hi 双份输入只有 clk 位不同」，
  与主线程 `_drive_io_inputs` 每半拍翻一次电平是同一件事。
- **对拍覆盖**：`test_jit_parity` 的拍频输入优先级改成
  ①被 reg_clk_slots 直驱的输入 → ②bundle 里名字叫 "clk" 的输入 → ③第一个输入。
  mcu1124 现在用真实时钟口打拍对拍，**46 个样本电路仍然 0 差异**。

### 修复三：接管瞬间继承主线程状态（不清零寄存器）

- 发现：`SWJitRunner.setup` 原来只 `jit.reset_state()`，mcu1124 从主线程切到子线程时
  5 个寄存器 Q 全部归零（探针可见：主线程末值 01110 → 接管后首帧 00000），
  表现为「灯全灭一下 / 计数器从头开始」。
- `setup(p_circuit, p_prog, p_clk_index, p_seed = {})` 新增可选 seed；`_seed_state` 把
  `{slots, q, lc}` 打进状态区：
  - slot 区 = 当前值；prev 区同当前值（首拍不制造「全部从 0 变 1」的假变化）；
  - lclk 区 = 各寄存器 last_clk（NONE 按 0）；
  - qhist = 两份历史各 reg_count 字节（前半相位 0、后半相位 1，与 `_emit_program` 对齐），
    两份都写当前 Q。
- `_jit_runner_for` 用 `cb["expr_vals"]` + `_reg_q_vals/_reg_clk_vals`（与
  `_ensure_cpu_backend` 灌 lock state 的同一来源）组 seed。

### 验收

- `test_jit_runner_snapshot` 新增用例四 `test_setup_seed_imports_register_state`：
  传「一半 1 一半 0」的 Q，setup 后立刻读 `jit.get_state()`，qhist 两个相位逐寄存器
  等于传入值（全 0 起点分不清「继承」与「被清零」）。4/0、89 断言。
- `test_jit_parity`（2/0、7 断言）、`test_clock_hz`（7/0、58）、`test_build_tick_switch`
  （3/0、26）、`test_io_clock_hz`（4/0、16）、`test_mod24_counter`（3/0、65）、
  `test_register_cascade`（3/0、8）、`test_register_reset`（5/0、17）、
  `test_virtual_real_hz`（5/0、13）、`test_big_circuit_clk`（1/0、5）、
  `test_render_refresh`（7/0、184）、`test_io_batch_parity`（3/0、8）、
  `test_robot_led_mcu`（11/0、127）、`test_ext_io_port`（10/0、44）、
  `test_swcir_bundle`（11/0、112）、`test_gdext_smoke`（3/0、32）—— 合计 750 断言全绿。

### 遗留

- 外部 clk 口的两重限流（tick 闸门 clk_gap_usec 与 _drive_io_inputs 的 _io_half_usec
  都是 16667µs）会因帧抖动丢相位，主线程阶段实测 17~20Hz 低于设定 30Hz；子线程接管后
  不受此影响（节拍在子线程）。要提主线程阶段的达速率，得把 _drive_io_inputs 的
  「差值判定」改成「累积器不漂移」，属于节拍口径改动，暂未做。
- mcu1124 这类「寄存器由内部逻辑打拍」的电路，JIT 依然按「一拍 = 两相位」推进，
  与主线程逐相位一致；但若电路里同时存在内置时钟元件与外部 clk 口（_resolve_clk_slot
  因多时钟源返回 -1 之后的退化路径），只保证外部口那一路的相位，属已知限制。

## 改造三十四：节拍「对齐周期」+ JIT 变化锥剪枝（分组版，实测 +30%）

### 一、子线程节拍改成「目标周期」

`SWCircuitRunner::_worker` 原来每个 chunk 跑完再**无条件睡满** gap，chunk 越重占空比越低：
100MHz 设定下 chunk=100000 本身要 ~3.3ms，再睡 31250µs → 白扔掉一半时间。
现在 gap 的语义是**目标周期（含本次 chunk 耗时）**：睡 `max(0, gap - spent)`，`spent` 是本轮
从 `t_beat` 到发布完成的实测耗时。`SWJitRunner.set_rate` 里的 `BATCH_GAP_USEC` 也按这个口径
写清楚（它是周期，不是纯睡眠）。

### 二、变化锥剪枝（线性版，暂名 cone）

思路：mcu1124 的 546 个门里只有 161 个依赖输入（每相位必跑），其余全靠寄存器 Q，而一相位
平均不到 1 个寄存器翻。给每个门算一份 `qmask`（传递依赖的寄存器集合），运行时拿
`param[20]` 的 32 位脏掩码去测，不脏就跳。

落地形态（`sw_circuit_jit.cpp` 的 `_build_cones` / `_emit_program`）：

- **每个门只发射一次**，不像上一版「锥副本」那样把门复制到多个锥里。
- 脏掩码两个来源：① qhist 灌回时 `qhist[ph][i] != seen[i]`（门看到的两拍前 Q 变了）；
  ② 锁存时 Q 槽值变化 `newQ != buf[q]`。
- 每 8 个连续可剪枝门打包成一个 chunk，组头一条 `test dword [r14+20], or(qmask); jz`，
  整组同生同死。`SW_CONE_CHUNK` 可覆盖组大小（A/B 用，默认 8）。
- 依赖输入/常量/多驱动槽的门 `cond = 0`，每相位必跑，并把 chunk 截断。

### 三、两个真 bug（都会静默算错，靠逐拍对拍抓出来）

1. **临时槽漏依赖**：`_build_prims` 会把 N 源 AND（n≥3）折成二源链，中间结果写进
   `slot_count` 之后的临时槽。qmask/depin 数组原来按 `slot_count` 开，这些临时槽恒为 0，
   下游门按它传播就丢寄存器位 → 46 个样本里 6 个电路分叉。改成按 `final_slot_count` 开。
2. **重算趟的剪枝口径错**（`led.swcir` 第 24 拍，4 个槽分叉）：CPU 的
   `if q_changed: _run_gates()` 是**全量重跑**，而且除了翻了的寄存器，其它寄存器的 Q 槽
   在锁存时也从 qhist 被改成真 Q。只按「翻位」剪枝重算趟，就会漏掉「没翻、但 Q 槽值变了」
   的那批下游门。修法是口径拆成两件事：**进不进重算趟看 `param[19]`（= q_changed，与 CPU
   逐字对齐）**，**重算趟的脏集看 `newQ != buf[q]`**。

### 四、实测（mcu1124：546 门 / 29 寄存器 / 604 槽，100MHz 设定 chunk=100000 gap=31250）

同一台机器、相邻两轮、纯算取 3 轮最好值（`jit.run(10000)` × 20）：

| 形态 | 代码量 | 纯算 拍/s | runner@100MHz 拍/s |
| --- | --- | --- | --- |
| 全量（临时对照开关，已删） | 15,594 B | 1.68M ~ 1.72M | 1.10M |
| **剪枝 chunk=8（当前默认）** | **18,720 B** | **2.30M** | **1.43M** |
| 剪枝 chunk=16 | 18,412 B | 2.20M | 1.40M |
| 剪枝 chunk=1（逐门） | 22,683 B | 0.97M（同期全量 1.34M）| — |
| 锥副本（上一版，已废） | 50,754 B | 0.77x | — |

结论：**分组版 +36% 纯算 / +30% runner**。逐门版和锥副本都是**负收益**——门体本身只有
~1.9 周期/门（前端解码受限），每门多两条指令的代价大于跳过 46% 门省下的。

### 五、验收

`test_jit_parity`（46 电路逐拍对拍，2/0、7 断言）、`test_jit_runner_snapshot`（4/0、89）、
`test_clock_hz`（7/0、58）、`test_gate_eval_parity`（1/0、1）、`test_engine_parity`（1/0、0）、
`test_swcir_bundle`（11/0、112）、`test_logic_runtime`（1/0、32）全绿。

## 改造三十五：位切片打包（多台同一电路，N=64 每拍 11.9µs）

### 一、先查清「值不值得做」

位切片内核（`SWBitBatchEval`，一个 64 位字的第 b 位 = 第 b 台）不是新写的——机器人组
（`SWBitBatchGlue`）和 IO 组（`SWIoBatchGlue`）一直在用。这次是把它当「多台打包」的底座补齐：
查覆盖率 → 修每拍白拷 → 加整拍入口 → 组兜底接入 → 正式对拍。

**覆盖率**：18 个样本 `.swcir` 共 46 条电路，`SWExprBuilder.build` 全部成功（46/46），
包含 mcu1124（546 门 / 604 槽 / 29 寄存器 / 429 条表达式）。→ **gate 后端版本的位切片不需要写**，
省掉一大块无效工程。

**口径**：mcu1124 存档只有 1 条 circuit（387 设备 / 1548 引脚），所以**单台 MCU 的吞吐不归这层管**
（那是改造三十四的 JIT）。位切片的收益只出现在「同一份 `.swcir` 被多台实体绑定」时——机器人组、
IO 数据链组，以及以后任何多台同电路的场景。

### 二、语义（与逐台 `SWLogicRuntime` 逐位对齐）

- N 台 × 1 位：第 b 位 = 第 b 台，布局 `slot * words + word`，容量 N ≤ 64×words。
- 九张平面：`buf / d_snap / reg_q / reg_clk / reg_valid / _wsnap / _wact / _wdirty / _wchg`。
- 寄存器：`rise = valid & ~last_clk & clk`，`newQ = (Q & ~rise) | (D & rise)`，D 读拍前快照；
  Q 翻了就再跑一遍组合；`clear_bit` 只清该位（删台不搬状态）。
- 一拍 = clk 低相位 + 高相位两次求值。`SWBitBatch.tick()` 是**单相位**，整拍靠 `tick_beat`。

### 三、改了三处

1. **steady 关时不再 detach `_wsnap`**：`tick_planes` 原来无论 steady 开不开都对 `_wsnap` 取
   `ptrw()`，每拍白拷一整份 buf（N=1024 时 77KB × 2 相位）。现在 steady 关直接传 `nullptr`，
   尺寸也不再校验。
2. **新增 `tick_beat`（C++）**：clk 整字写 0 → `tick_raw` → 写 -1 → `tick_raw`，两相位一次跨语言
   调用。省下第二次 Array 往返与九张平面的二次 detach。`SWBitBatch.tick_beat()` 走原生，没原生时
   用 GDScript 兜底（整字写 clk + 两次 `tick()`）。
3. **组兜底路径接入**：`SWBitBatchGroup.step_high` 原来「所有子电路写低 → 全 tick → 全写高 → 全 tick」，
   现在逐子电路 `tick_beat`。合法性来自「子电路之间没有共享连线」，所以「每条低+高」与
   「所有低 → 所有高」等价（`_rebuild_clk_slot_targets` 按子电路去重取各自的 clk 口）。

### 四、实测（mcu1124：546 门 / 604 槽 / 29 寄存器，每配置 40 拍，三轮取中位数）

逐台基准 = 每台一份 `SWLogicRuntime`（表达式后端），**14.6 µs/台/拍**（N=8 时 40 拍 4.5~4.9ms）。

| N（台） | 两次 tick（改前 DLL） | 两次 tick（改后） | `tick_beat` | 每台每拍 | 等效逐台加速 |
| --- | --- | --- | --- | --- | --- |
| 8 | 17.6 | 18.3 | **13.0 µs/拍** | 1.63 µs | ~9× |
| 64 | 24.3 | 15.8 | **11.9 µs/拍** | 0.19 µs | ~78× |
| 256 | 26.4 | 24.1 | — | 0.09 µs | ~155× |
| 1024 | 60.8 | 58.5 | **49.0 µs/拍** | 0.048 µs | ~300× |
| 64（steady 开） | 20.9 | — | 13.9 µs/拍 | 0.22 µs | ~66× |

- **`tick_beat` 的同轮收益最可靠**：N=64 三轮 1.33 / 1.34 / 1.47×，N=1024 1.26 / 1.31 / 0.96×。
  40 拍总量只有 0.5~2.5ms，落在计时抖动 ±15% 里——N=8 三轮 16.4~28.0 就是这么飘的。
- 「两次 tick」在 N=64 上看到的 -35%（24.3 → 15.8）我倾向按噪声/编译布局看待：同样改动在
  N=1024 只 -4%，而 `_wsnap` 白拷成本应随 N 线性涨，实际没涨。**别把 15.8 当准确收益。**
- **steady 开在钟控电路上是负收益**（13.9 > 11.9，慢 17%）：每拍 clk 都翻 → Q 必翻 → 永远不是
  不动点，只剩快照/比对的开销。机器人组之所以开 `steady_skip`，是因为它事件驱动、大多数拍真不动。
- 硬下限是平面搬运：N=1024 时 buf 就是 604×16×8B = 77KB，每拍进出各一趟。N 再大要按字分片。

### 五、验收

新增 `test_bit_batch_multi`（6 用例 / 28 断言，全绿）：

- `test_multi_instance_parity`：mcu1124 + led，N=3（单字）与 N=70（跨字），24 拍逐 slot 对拍。
- `test_tick_beat_matches_two_ticks`：`tick_beat` 与两次 `tick` 逐位一致（steady 开/关各一遍）。
- `test_steady_skip_parity`：稳态跳过开启后仍与逐台一致（70 台跨字）。
- `test_expand_keeps_old_state`：8 台跑 8 拍 → 扩到 70 台，老台状态保住。
- `test_register_seed_isolated`：台 1 预置非零 Q，其它台不受串扰。
- `test_clear_bit_isolated`：清台 2 不影响台 0/1/3。

回归：`gdext_smoke`（3/0、32）、`io_batch_parity`（3/0、8）、`robot_bit_batch`（6/0、2458）、
`robot_glue_parity`（2/0、6），合计 2504 断言全绿。

已知限制：`tick_beat` 只保证一个 clk 口的相位（与 JIT 的单时钟源假设同口径），多时钟源电路仍走
两次 `tick`。

---

## 改造三十六：位切片机器码 JIT + AVX2（多台打包轮从「逐字解释」改「直线汇编」）

### 一、改了什么

改造三十五把多台打包的**语义与调度**修好了（N=64 每拍 11.9µs），但求值本体还是 C++ 逐字循环。
这一轮把段表直接展开成 **x64 直线机器码**（`SWBitSliceJit`，在 `sw_bit_batch_eval.cpp` 里），
每相位一次 `fn(int64_t *buf)` 调用跑完全部段：

1. **叶子函数 ABI**：MS x64 约定 buf 在 rcx；全程只用 rax / ymm0 / ymm1，不碰 callee-saved、
   不开栈帧、不调子函数、没有一条分支。
2. **四类段的发射**：copy（`mov`，AVX2 时 `vmovdqu` 对拷）、and（`mov`+`and` / `vmovdqu`+
   `vpand`）、not（`mov`+`not` / `vmovdqu`+`vpxor`）、const（`mov qword [rcx+d], imm32`）。
   段内 n=w 个字连续，w≥4 时 4 字一块向量化、尾数走标量。
3. **编码器自限子集**：`[rcx+disp]` 的 `_mem()` 自动选 disp8（0x41）/disp32（0x81），几百上千门
   的段表主要吃 I-cache，短编码就是性能；末尾有 AVX 用就补 `vzeroupper`。
4. **AVX2 检测**：`CPUID.1:ECX.bit28/27` → `CPUID.7.EBX.bit5` → `XCR0 & 0x6`，缓存在进程内；
   不可用就发标量机器码，行为完全不变。

### 二、遇到一个真 bug：VEX2 的 vvvv 位

AVX2 一上，`robot_bit_batch` 的扩容用例（words 1→4 首次触发向量路径）确定性漂移
（第 1/3/5 拍 24，期望 25/26）。定位链：A/B 探针（JIT 开/关逐拍对比）→ C++ 内 jit/解释器逐字
对拍（**几乎所有 slot 的 word0 低 32 位被清零**）→ 导出机器码用 Python 反汇编核对（字节与位移
全部符合预期，排除发射逻辑）→ 环境变量分类禁用（只有 NOT 向量化能复现）→ 在 Python 里 ctypes
直接执行机器码 + 前缀二分，锁在第一条 `vpcmpeqd` 上。

根因：造全 1 掩码的 `vpcmpeqd ymm1, ymm1, ymm1` 第二字节写了 `0xED`。VEX2 第二字节是
`[R vvvv L pp]`，vvvv 存的是**寄存器号取反**；`0xED` 的 vvvv=1101 → 实际是 ymm2，
指令成了 `vpcmpeqd ymm1, ymm2, ymm1`（比较两个**数据寄存器**的 32 位分量），掩码变垃圾。
正确字节 `0xF5`（vvvv=1110 → ymm1）。最小 C++ 验证程序当初「通过」纯属新进程里 ymm1/ymm2
恰好都为 0（相等→全 1），是假阳性——**向量指令的验证必须先用非平凡初值跑最小复现**。

### 三、实测（mcu1124 存档 705 槽，`tick_beat` 整拍 = clk 低/高两相位，1200 拍三轮中位数）

| 台数 | words | 标量机器码 µs/拍 | +AVX2 µs/拍 | 提速 |
| --- | --- | --- | --- | --- |
| 64 | 1 | 4.91 | 4.95 | —（无向量化，口径校验）|
| 128 | 2 | 6.06 | 6.02 | —（同上）|
| 192 | 3 | 7.41 | 7.13 | —（同上）|
| 256 | 4 | 7.71 | 7.07 | 1.09× |
| 384 | 6 | 9.66 | 8.90 | 1.09× |
| 512 | 8 | 11.25 | 10.13 | 1.11× |
| 1024 | 16 | 17.25 | 15.71 | 1.10× |

- 每多一个 word 的边际成本 0.82µs → 0.72µs；固定开销 ~4.9µs（两相位锁存/快照/平面往返），
  所以 AVX2 对**整拍**的收益是 ~10%，对**求值本体**更高但被固定部分摊薄。
- 机器人场景（32 MCU × 8 LED = 256 台，words=4）：**7.07µs/拍 ≈ 141kHz**；120Hz 的刷新需求
  余量四个数量级，瓶颈早已不在电路求值。
- words 1~3 不向量化（4 字块起步），因为机器人/IO 组主力场景的台数基本落在 w=4 以上，
  2/3 字再补特化收益不值。

### 四、验收

9 个相关文件全绿：`beat_full`(8/0)、`beat_runner`(10/0)、`bit_batch_multi`(6/0)、`io_batch_parity`(3/0)、
`io_beat_native`(4/0)、`io_native_glue`(4/0)、`robot_bit_batch`(6/0、2458 断言)、`robot_glue_parity`(2/0)、
`robot_led_mcu`(11/0)，合计 2912 断言。其中 `robot_bit_batch` 的扩容用例（words 1→4）是
AVX2 路径的守门用例。

已知限制：JIT 假设单一 clk 源（与 `tick_beat` 同口径）；`w<4` 走标量块；代码页是 RWX
（与既有 `SWCircuitJit` 同款待办：W^X 拆分）。

---

## 改造三十七：实体批量绑定/粘贴/读档的 O(N²) 消除（18432 台从分钟级降到 ~2 秒）

### 一、问题

「粘贴一大片物品」与「加载 18432 台物品的存档」都要几分钟。headless 探针（4096 台 LED/MCU/机器人，
同一模板逐台 `set_bundle`）拆开单台成本后发现，瓶颈**不在**电路求值，而是四条随台数平方/线性恶化的路径：

| 分段（4096 台累计） | 改前 | 改后 | 归因 |
| --- | --- | --- | --- |
| `_io_total`（每台绑定时全表扫一遍数 io 台） | 3017.5 ms（74%） | 3 ms | `Array` 全表 for → 增量计数台账 |
| `set_bundle`（含方向口表/时序清单重建） | 887 ms（22%） | 67.6 ms | 每台重解析端口名 → 按模板缓存 |
| `SWIoBatch.alloc_bit`（每 64 台扩一次平面） | 162 ms | 68 ms | 逐字扩 → 容量翻倍 |
| 其中 dir_outs/dir_ins 重建 | 255.7 ms | 13.8 ms | 接口清单模板缓存 |
| 其中 `_rebuild_trace_flags` | 71.8 ms | 9.7 ms | 同上 |
| 其中 `_sync_trace_names` | 44.6 ms | 8.4 ms | 同上 |

单台绑定成本（LED 1019.5µs → **42.8µs**，23×；MCU 940µs → **32.3µs**，29×；机器人 246µs → **29.9µs**，8×）。

### 二、改了什么

1. **数据链台数台账**（`sw_entity_layer_system.gd`）：`_io_total(file)` 原来每绑一台就遍历全部实体数
   「同文件的 io 台」，第 N 台是 O(N)。改为 `_io_file_counts`（file→台数）+ `_io_counted_file`
   （entity→file）增量维护。必须单独记住实体当前记在哪个文件下的原因：`set_bundle` 是**先改
   `circuit_file` 再回调** `bundle_changed`，解绑时从实体上已经读不到旧文件名。
2. **集合镜像**：`_beat_ents`/`_io_ents`/`_dir_ents` 三张热表各配一个字典（`_beat_set`/`_io_set`/
   `_dir_set`）做 O(1) 查重，替换 `Array.has/erase` 的线性扫描；`remove_entity`/`clear_entities`/
   `_rebuild_beat_ents`（每 128 拍的全表校验）三处同步维护。
3. **位平面扩容翻倍**（`sw_io_batch.gd` / `sw_bit_batch_group.gd`）：`alloc_bit` 原来默认「每 64 台扩
   一个 64 位字」，每次扩容都把全部平面逐槽拷贝（`slot_count × words`），1 万台就是 156 次全量拷贝。
   改为「容量不够才扩、一次翻倍」→ log2(N) 次。
4. **接口清单模板缓存**（`sw_robot_entity.gd`）：同一份 .swcir 模板绑给上万台时，trace 清单 / 读法位图 /
   方向口表各台完全相同。新增 `static _iface_cache`（key = 模板实例 id，值里持有模板引用防 id 复用；
   上限 128 个整体清空），`_sync_trace_names` / `_rebuild_trace_flags` / `_rebuild_dir_io` 全部走缓存。
   方向口表是**共享只读数组**（构建后再无人写，grep 已核），各台直接挂同一份。
5. **删除 O(1) 化**：`remove_entity` 原来 `_entities.find` + `remove_at`（每次删都扫全表 + 搬后半段），
   批量剪切上万台是 O(N²)。改为 `_ent_idx` 字典定位 + swap-remove（末位补洞、`pop_back`）。
   实体数组顺序无业务含义（寻址全靠 `_occupied`/`_uid_map`，时序/位号也不按此序分配）。

### 三、踩坑：alloc_bit 扩容条件写反导致指数爆炸

第一版写成无条件 `ensure_capacity(maxi(next_bit, capacity * 2))`，而 `ensure_capacity` 里
`capacity = n` → **每 alloc 一次容量就翻一倍**（2、4、8…）。实测单台 alloc 累计 209.5 秒、满屏
`Out of bounds set index (PackedInt64Array)`、用例超时。修正为
`if next_bit >= capacity: ensure_capacity(maxi(next_bit + 1, capacity * 2))`。
教训：扩容函数若把「目标容量」直接当新容量，调用点的守卫必须严格「不够才调」。

### 四、实测（headless 探针，同一模板批量落子）

| 场景 | 改前 | 改后 |
| --- | --- | --- |
| 4096 台绑定（LED/MCU/机器人混合） | 4.18 s / 3.85 s / 1.0 s | 175 ms / 132 ms / 122 ms |
| 18432 台 `load_from_dict`（读档重建） | 3772 ms | **2046 ms** |
| 18432 台带 state 重建 | — | 2247 ms |
| 18432 台模拟粘贴（144 模板 × 128 位置） | ~18 s+ | **2057 ms** |

剩余 2 秒里约 0.9 秒是逐台 spawn 的固有成本（`ROBOT_ENTITY.new` + `SWBuildCreator` 建渲染项 +
`addBuild` 入区块 + `entities_changed`），已不属于绑定路径；再优化需要改「批量建实体」接口本身。

### 五、验收

本轮相关回归全绿：`robot_led_mcu`、`beat_full`、`io_beat_native`、`robot_bit_batch`、`robot_clipboard`、
`io_batch_parity`、`beat_runner`（7 文件 2927 断言）；`dir_event_driven`、`dir_gather`、`dir_multi_bit`、
`dir_native_glue`、`dir_wire`、`io_cascade_batch`、`io_clock_hz`、`io_custom_name`、`io_dir_port`、
`io_native_glue`、`io_port_order`、`io_refresh_event`（12 文件 528 断言）；`robot_act_parity`、
`robot_batch_scene`、`robot_scene` 等（`remove_entity` swap-remove 的直接调用方）。

---

## 改造三十八：节拍调度退出主线程（空闲模式：clk 再高也不拖帧）

### 一、问题

clk 拉高帧率掉到 ~2FPS。日志 `[beat-perf] frames=60 beats/frame=0.5 tick_ms_avg=58.61 high_ms=0.01
low_ms=58.58 us_per_beat=117171`：IO 求值早已在 P7 runner 子线程（high≈0.01ms 可以证明），但主线程仍在
**逐半拍**执行整拍流程：

- 每个半拍都要调 `step_beat_high/low`；`step_beat_low` 帧尾 `_flush_visual()+flush_render()`，其中
  `_io_runner_frame → _io_runner_poll` 逐台落地快照（beat_ticks、`_lvl` 逐口、颜色逐台）；
- 前馈钳制把每物理步压到**最少 1 个半拍**，而 Godot 每渲染帧最多补 8 个物理步
  （默认 `max_physics_steps_per_frame=8`）→ 8 × 58.6ms ≈ 470ms/帧 ≈ 2FPS。

即：runner 只搬走了「求值」，「结果落地 + 节拍调度 + 视觉提交」仍随 clk 线性增长。

### 二、改了什么

1. **`main_beat_idle()`**（`sw_entity_layer_system.gd`）：判定「主线程这一拍有没有必须自己推进的电路」——
   无机器人组（`_beat_ents` 空）且 IO 链已交给 runner（或正在后台生成）→ 空闲。
2. **`render_frame_poll()`**：渲染帧末 poll 一次快照 + 提交一次视觉，替代「每半拍刷一次」；
   runner 一帧跨多拍时差分已在 C++ 合并成最后一次，不必逐拍搬。
3. **`_advance_impl`**（`sw_robot_tick_module.gd`）：空闲模式不再调 `tick_high/tick_low`，只记拍数、
   发相位；高拍率（>16 半拍/步）只补发帧末最终电平，不进逐半拍循环——否则 100kHz 下
   每秒几十万次信号 + 载荷字典，主线程照样被淹。
4. **`SWRobotTick._process → render_frame_poll()`**：主线程「取数据 + 刷新物品」的统一入口。

非空闲（有机器人组，或 runner 不可用回退主线程）路径**原样保留**。

### 三、物理步现在做什么

| 模式 | 条件 | 物理步的工作 |
| --- | --- | --- |
| 空闲 | 无机器人组，IO 链在 runner 上 | 只做时钟记账：累计 delta、记拍数、发相位（高拍率折叠成 1 次）+ 每帧写拍长 → 单步 µs 级，与 clk/台数无关 |
| 非空闲 | 有机器人组，或 IO 链回退主线程 | 仍是固定步长逐半拍执行整拍——动作位图必须与主线程动作同拍，属于设计约束 |

物理步（`_physics_process`）保留的原因：空闲模式下它只是记账器（固定步长、不受帧率抖动影响）；
非空闲场景需要它做固定步长的电路推进。真正的数据链时钟在 runner 自己手里（`io_runner_half_us`，
每物理步由 `_write_beat_period` 同步一次）。

### 四、验收

- 新增 `test_main_beat_idle`（4 用例 12 断言）：空闲不碰实体层 / 高拍率只发帧末相位 / 非空闲旧路径不变。
- 回归：`beat_build_async`、`beat_full`、`beat_runner`、`io_batch_parity`、`io_beat_native`、`io_native_glue`、
  `main_beat_idle`、`robot_clipboard`、`robot_led_mcu`、`robot_runtime`、`robot_scene`（11 文件 1519 断言）；
  `dir_*` 5 个、`io_cascade_batch`、`io_clock_hz`、`io_custom_name`、`io_dir_port`、`io_port_order`、
  `io_refresh_event`、`robot_bit_batch`、`entity_anim_batch`、`entity_visual_release`、`virtual_real_hz`
  （15 文件 3018 断言）；`build_tick_switch`、`clock_hz`、`robot_beat_parity`、`robot_act_parity`、`tc_timing`
  （5 文件 1004 断言）。合计 31 文件 5541 断言全绿。
- `test_split_scene` 有 12 个**存量失败**（测试仍调用已不存在的 `get_active_pane`/`apply_output_levels`；
  `step_once` 双 pause 多计一个相位——HEAD 同款），与本次改动无关。


