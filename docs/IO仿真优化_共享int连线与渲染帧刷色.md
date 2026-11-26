# IO 仿真优化：方向链共享 int 连线 + 刷色移到渲染帧

> 需求来源：用户提出「放置时就建立好 out/in 对应关系，MCU 的 3 个 out 与 LED 的 3 个 in
> 公用一个 int 的前 3 位，再用两个 int 做轮询；刷色不要每拍做，改为每帧重绘时从数据取当前值刷颜色」。
> 两条都是**灰度旗标 + 对拍零差异**，默认关，可随时回退。本文记录实现、验收与**诚实的性能实测**。

## 1. 背景：原路径为什么贵

当前场景（2 MCU + 38 LED）每拍 IO 仿真约 1900µs，分布（见 `docs/perf_distribution_2mcu_38led.png`）：

| 段 | µs/拍 | 占比 | 内容 |
|---|---|---|---|
| 方向链 高+低 | ~1024 | 53% | 相邻 IO 台方向端口传播（东发→右邻西收） |
| io_high | ~420 | 22% | 其中 p2 读输出刷色 ~232µs |
| flush 高+低 | ~346 | 18% | 脏台补算（含 LED 刷色） |
| io_low | ~139 | 7% | clk 落低求值 |

- **方向链**：逐 link 四步——读发送方输出（字典查掩码）→ 比对 sent 缓存 → 变则写接收方输入 → 标脏。
  活跃链每端口每相位都变，跳过优化不触发，退化成逐口完整 GDScript 字典读写 ×2 相位。
- **刷色**：每拍 p2 与 flush 都读 3 位 `led_out_0..2` 算色号刷 tint。高 clk 下一帧多拍，颜色被重复算多次，
  但屏幕一帧只显示一次——多余。

## 2. 实现 A：方向链共享 int 连线轮询（`dir_wire_enabled`）

**思路落地**：放置期（`_build_dir_links`）把每条链（发送方 × 方向 × 邻居）的 N 个口解析成对应关系，
打包进一个 int；每相位用 `cur`/`last` 两个 int 轮询，整链未变就一次比较跳过。

- `scene/entity/sw_robot_entity.gd`：新增 `dir_wires: Array`（换电路时随 `dir_links` 一起作废）。
- `scene/entity/sw_entity_layer_system.gd`：
  - 旗标 `dir_wire_enabled`（默认 false）+ 诊断计数 `perf_dir_wire_skipped`。
  - `_build_dir_links` 同时建 wires：每方向一条 `[邻居, oid, N, out名表, in名表, sent表, last=-1, wire_oid=0]`。
    `last=-1`/`wire_oid=0` 保证首推必写（与逐 link 的 `sent=[-1,0]` 同口径）。
  - `_step_dir_links_wire(high)`：pack 发送方 N 个输出 → `cur`；
    `cur==last 且 oid==wire_oid` → 整链跳过（双 int 轮询）；否则 `diff=cur^last`（邻居换了则全位），
    逐变更位写接收方输入 + 更新 sent + 标脏。读写复用逐 link 同一套 helper（`_read_out_masked`/`_write_dir_in`），
    保证语义逐位一致。
  - `_step_dir_links` 顶部：`dir_native` 优先（已启用原生则走原生），否则 `dir_wire_enabled` 走共享 int 路径。

**对拍**：`test/circuit/test_dir_wire.gd`（10/0）——稳态跳过、耦合链、换邻居（oid 变全位重推）、
中途切换（先逐 link 跑再开 wire 续跑，终态一致）。

## 3. 实现 B：刷色移到渲染帧（`led_color_at_render_enabled`）

**思路落地**：每拍/每相位不再读色刷 tint；改在帧末视觉提交（`_flush_visual`）时从批量组当前输出字取色统一刷一次。

- 旗标 `led_color_at_render_enabled`（默认 false）+ 诊断计数 `perf_led_color_render`。
- 4 处逐拍/逐相位刷色加 `and not led_color_at_render_enabled` 守卫：`_step_io_ents` p2、
  `_chain_refresh_outputs`、`try_fast_forward_io`、`_flush_io_dirty`。**data_out 读取不受影响**（p3 推右邻仍要）。
- `_flush_visual` 顶部调 `refresh_led_colors_at_render()`：遍历 LED 读当前色刷 tint（同口径同色早退），
  本帧变色随这次 `_pending_tint` 上传。一帧多拍只刷一次。
- **可观测兜底**：`led_color` 缓存只在渲染帧更新；`io_state_of` 查询时改用 `_led_color_index_now(e)`
  懒计算「此刻」的色（纯函数，不改 tint），面板/存档读到的色不滞后。生产代码读 `e.led_color` 仅此一处。

**对拍**：`test/circuit/test_color_render.gd`（104/0）——稳态、耦合（每拍渲染后对拍）、
可观测懒计算（渲染前 `io_state_of`==现算色，渲染后缓存追上）、一帧多拍（K 拍只渲染一次终态==每拍渲染）、计数。

## 4. 性能实测（本机 headless，2 MCU + 38 LED，诚实结论）

### 4.1 逐拍配置（µs/拍，`test_perf_profile_scene.gd`）

| 配置 | total | 方向链高+低 | p2 刷色 | vs default |
|---|---|---|---|---|
| default（线上默认） | 1978 | 1051 | 238 | — |
| **wire**（A 单独） | 1846 | 947 | 229 | **−7%** |
| **native**（C++ 方向链，已实现） | 1361 | 449 | 234 | **−31%** |
| optimized（全灰度开） | 1378 | 441 | 264 | −30% |

> 注：wire_color 的逐拍数（1459）不含渲染刷色（`_one_beat` 不调 `_flush_visual`），不能直接比；
> 含渲染的公平对比见 4.2。

### 4.2 多拍/帧（含渲染刷色，量化 B 的解耦收益）

| K（拍/帧） | default | color_render（B） | B 省 | wire+color（A+B） | 合计省 |
|---|---|---|---|---|---|
| 1 | 1922 | 1780 | 7.4% | 1706 | 11.2% |
| 8 | 1934 | 1611 | 16.7% | 1517 | 21.5% |
| 32 | 1940 | 1590 | 18.0% | 1497 | 22.8% |

渲染刷色本身约 230–340µs/帧（遍历 38 LED 各读 3 位）；K=1 时它每拍都发生（净省 7%），
K≥8 时被多拍摊薄（净省 ~18%）。**clk 越高（一帧拍数越多），B 越省**——正是解耦的意义。

### 4.3 诚实结论

1. **A（GDScript 共享 int 轮询）真实但温和**：整拍 −7%、方向链 −10%。它把逐口字典比对换成整链双 int 轮询 +
   按位 diff 写，活跃链每拍都变时整链跳过很少触发，故收益有限。
2. **方向链的最大杠杆仍是已实现的 C++ 原生路径 `dir_native_enabled`**（整拍 −31%、方向链 −57%），
   远优于纯 GDScript 的 A。**若可接受 C++ 扩展，开 `dir_native` 比开 `dir_wire` 划算得多**；
   A 的价值是不依赖 C++ 的纯 GDScript 备选。两者互斥（native 优先）。
3. **B（刷色渲染帧）按帧率解耦**：低 clk（1 拍/帧）省 7%，高 clk（≥8 拍/帧）省 ~18%。
   代价：颜色按帧率更新（屏幕本就一帧一次，无视觉损失）；`led_color` 查询懒计算保可观测。
4. **A+B 合计**：1 拍/帧省 11%，高 clk 省 ~23%。若再叠加 `dir_native`（替换 A），方向链还能再降一大截。
5. 测的是 **IO 仿真节拍 CPU**，不含 GPU 渲染；场景无机器人，IO 即每拍主开销。耗时数字是本机噪声下的量级参考，
   不作验收断言（验收门是「对拍零差异」）。

## 5. 使用方式

两条都是 `SWEntityLayerSystem` 的实例旗标（默认关）：

```gdscript
sys.dir_wire_enabled = true            # A：方向链共享 int 轮询（纯 GDScript）
sys.led_color_at_render_enabled = true # B：刷色移到渲染帧
# 方向链最大杠杆（C++，与 A 互斥、优先）：
sys.dir_native_enabled = true
```

诊断计数：`perf_dir_wire_skipped`（A 整链跳过台次）、`perf_led_color_render`（B 渲染刷色台次）。

## 6. 验收汇总（headless 单文件，全绿）

- 新增：`test_dir_wire` 10/0、`test_color_render` 104/0。
- 回归（旗标默认关，无破坏）：`test_dir_event_driven` 10/0、`test_dir_native_glue` 12/0、
  `test_io_refresh_event` 10/0、`test_io_native_glue` 62/0、`test_robot_led_mcu` 127/0、
  `test_io_fast_forward` 19/0、`test_virtual_real_hz` 13/0、`test_register_cascade` 8/0、
  `test_swcir_bundle` 112/0、`test_clock_hz` 41/0、`test_tc_bundle_parity` 775/0。
- profiling：`test_perf_profile_scene` 15/0（数据入档 `_tmp_perf_profile.json` / `_tmp_perf_color_batch.json`）。

## 7. 已知局限 / 后续

- A 与 `dir_native` 互斥（native 优先）；要拿方向链最大收益应开 native，A 是无 C++ 时的备选。
- B 的渲染刷色遍历全部 LED（含离屏）；后续可叠加 P5 LOD（`lod_render_cull_enabled`）只刷可见 LED，进一步省。
- 共享 int 当前是「每链一个 cur/last」；若要进一步零拷贝（发送方输出位平面即接收方输入位平面），
  需重构批量组位平面布局，是更大改动，本次未做。