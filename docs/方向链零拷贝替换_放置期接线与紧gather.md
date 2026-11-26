# 方向链替换：放置期接线 + 紧 gather（保语义，对拍零差异）

> 目标来自用户反馈：「为什么方向链还在，我上面的优化就是为了替换掉方向链」。
> 之前的 `dir_wire`（共享 int 轮询）只是把逐 link 传播**优化**了 ~7%，传播 pass 仍然存在。
> 本次把方向链的「读发送方 → 比对 → 写接收方 → 标脏」逐 link 解释执行，替换成
> **放置期一次性解析接线 + 每相位扁平紧 gather**，传播 pass 退化为一段无字典查找、
> 无数组分配、直接位平面读写的紧循环。灰度旗标 `dir_gather_enabled`，默认关，对拍零差异。

## 1. 为什么不能「字面零拷贝」

收发双方（MCU 组、LED 组）的输入/输出位平面是**两块独立内存**（`SWIoBatch` 各组各 `SWBitBatch.buf`），
且求值器 `SWBitBatch.tick()` 从**自己的 buf** 读输入。要让接收方输入位真正别名到发送方输出位，
必须改 C++ 求值器去读外部位平面，并引入跨组依赖序求值——那会让多级链「当拍立即收敛」，
**改变现有故意的一拍纹波语义**（见下），波形对拍失败。

用户已确认走**保语义**路线：放置期接好线 + 紧 gather，保留 exact 一拍纹波，不改 C++。
这是「替换掉方向链解释执行」的实际可行形态：拷贝仍在（两块内存的物理事实），
但昂贵的逐 link 解释 pass 被一段紧 gather 取代。

## 2. 必须保留的语义（对拍基准）

`scene/entity/sw_entity_layer_system.gd:2016-2018` 注释明示：方向链故意**两阶段**——
「先读完所有发送方输出，再统一写接收方输入，本拍谁都读不到本拍刚写的值」→ 确定性（与遍历序无关）。
配合 `_flush_io_dirty` 相位末补算 = **每相位 2-pass settle**；多级链 A→B→C 每相位只前进一跳
（C 滞后 B 一拍）= **故意的一拍延迟纹波**，与 data_out「取上一拍」同口径。

因此 gather 严格复刻：阶段一读全部发送方 → 阶段二统一写接收方 → 复用同一个 `_flush_io_dirty` 补算。
**不**改成依赖序单 pass 立即收敛。

## 3. 实现（`scene/entity/sw_entity_layer_system.gd`）

- 旗标 `var dir_gather_enabled: bool = false` + 计数 `var perf_dir_gather_links: int = 0`。
- `_step_dir_links` 优先级：`native → gather → wire → 逐link`。
  `if dir_gather_enabled and _ensure_dir_gather(): _step_dir_links_gather(high); return`。
- **放置期解析**（`_ensure_dir_gather`，`_dir_gen` 或组 `gen` 变化时重建）：
  遍历 `_dir_ents`，复用 `_build_dir_links` 的邻居/端口配对，把每条 link 预解析成扁平表：
  发送方 `(组, out_fl 基底, wi=bit>>6, sh=bit&63)`、接收方 `(组, io_slot, in_fl 基底, wi, m=1<<sh, im=~m, name, entity, oid)`。
  收发双方都必须是批量 IO（`io_slot && bundle==io_slot && io_batch`），否则 `_g_ok=false` 回退逐 link。
  `sent_val`(PackedInt32Array, -1) / `sent_oid`(PackedInt64Array, 0) 扁平缓存，**免逐 link 的 2 元 Array 分配**。
- **每相位紧 gather**（`_step_dir_links_gather`）：
  - 阶段一：`while i<n` 直接读发送方 `grp.batches[fl[k]].buf[fl[k+1]+wi]>>sh&1`（多基底 OR）→ `_g_cur[i]`。
    **buf 每相位重取**（native tick 后 COW 引用会变）。
  - 阶段二：`v==sent_val[i] && oid==sent_oid[i]` → 整链跳过；否则 `before=dslot._lvl.get(name,0)`，
    写 `dslot._lvl[name]=v` + 直接位运算 `(dbuf[o]&im)|setm`，更新 sent，`v!=before` → `_mark_io_dirty(ent)`。
  - 之后由调用方照常 `_flush_io_dirty(high)` 补算（与逐 link 路径同一函数 → exact parity）。

读写口径与逐 link 完全一致（同一 `io_slot._lvl` shadow + 同一位平面），故逐位零差异。

## 4. 验收

### 对拍（`test/circuit/test_dir_gather.gd`，5 用例 12/0）
vs 逐 link 路径，`_snapshot` 读 `input_west_0/1/2 + led_out_0/1/2 + output_east_0/1/2 + data_out + led_color`：
稳态跳过 / 耦合（`perf_dir_gather_links>0`，关时 `==0`）/ 多级链 8 LED / 换邻居（同格 spawn 新 oid 全位重推）/
中途切换（逐 link 8 拍 → 开 gather 续跑终态一致）。

### 全量回归（headless 单文件，全绿）
`test_dir_event_driven 10/0`、`test_dir_native_glue 12/0`、`test_dir_wire 10/0`、`test_io_refresh_event 10/0`、
`test_io_native_glue 62/0`、`test_robot_led_mcu 127/0`、`test_io_fast_forward 19/0`、`test_virtual_real_hz 13/0`、
`test_swcir_bundle 112/0`、`test_clock_hz 41/0`、`test_register_cascade 8/0`、`test_tc_bundle_parity 775/0`。
`test_robot_scene 738/2`——2 失败为**预存** dir-IO 东邻信号问题（与本次无关，已隔离证明）。

## 5. 性能实测（本机 headless，诚实结论）

![方向链替换实测](perf_dir_gather_replacement.png)

### 当前场景（1 MCU + 5 LED，`_robot_scene.json`，300 拍 mean）
| 配置 | 整拍 µs/拍 | 方向链(高+低) µs | vs default |
|---|---|---|---|
| default（逐 link） | 402 | 174 | — |
| wire（共享 int） | 389 | 161 | −3% |
| native（C++） | 326 | 99 | −19% |
| **gather（紧 gather）** | **275** | **48** | **−32%** |
| **gather + 渲染帧刷色** | **219** | **49** | **−46%** |

**gather 的方向链 48µs，比 C++ native 的 99µs 还快约 2×**。原因：native 每相位仍有
GDScript↔C++ 边界 marshalling（`output_words` 收集 + `scan` + 写回）；gather 是纯 GDScript
紧循环、零边界 crossing、零分配、预解析基底直接位运算。小场景下边界开销占主导，gather 胜。

### 规模缩放（1 MCU + N LED 一排，方向链 µs/拍）
| N LED | default | native | gather | gather vs default | vs native |
|---|---|---|---|---|---|
| 10 | 305 | 151 | 82 | −73% | −46% |
| 40 | 1072 | 458 | 273 | −74% | −40% |
| 60 | 1577 | 667 | 401 | −75% | −40% |

gather 的优势**随规模保持**（方向链省 73–75%），整拍省 36–41%（其余为 io_high/flush 等不变项）。
n_led≤60 保证 LED 组单字（<64 位），三条路径读位口径一致、公平对比。

### 诚实边界
- 测的是 **IO 仿真节拍 CPU**，不含 GPU 渲染。
- gather 仅在**收发双方都批量 IO** 时生效（`BATCH_MIN_IO=1`，IO 物品恒批量）；否则回退逐 link。
- 逐 link 路径的 `_read_out_masked` 只用 `output_mask` 头字，**bit≥64 会误读 0**（既有局限）；
  gather 用正确字下标 `bit>>6`，>64 位/组时反而更正确。对拍/缩放均用 <64/组保证三路一致。
- `dir_gather` 与 `dir_native` 互斥（native 优先）；要拿 gather 收益需 `dir_native_enabled=false`。
- 默认关，灰度对拍零差异后才考虑默认开。

## 6. 使用

```gdscript
sys.dir_gather_enabled = true      # 开启紧 gather 替换（默认 false）
sys.dir_native_enabled = false     # 与 native 互斥，native 优先
# 可选叠加渲染帧刷色：
sys.led_color_at_render_enabled = true
```

数据入档：`res://_tmp_perf_profile.json`（当前场景各配置）、`res://_tmp_perf_gather_scaling.json`（缩放）。
图表：`docs/perf_dir_gather_replacement.png`。