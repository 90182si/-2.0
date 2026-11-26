# MCU 带多 LED：clk 刷新率优化点（实测归因）

场景：1 台 MCU + N 台 LED 串成链（绑 `user://saves/mcu.swcir` / `led.swcir`），headless 逐拍实算，
分段计时（`io_perf_split`），200 拍均值。图：[perf_mcu_led_clk_opt.png](perf_mcu_led_clk_opt.png)。

clk 刷新率上限 ≈ 1e6 / 每拍µs（逐拍实算口径，不含虚拟快进）。

## 100 LED 每拍耗时分段（µs）

| 配置 | total | p1 写clk+组求值 | p2 读输出刷色 | p3 推右邻 | 方向链 | flush | io_low | 实算clk上限 |
|---|---|---|---|---|---|---|---|---|
| default | 3916 | 306 | 695 | 116 | 2203 | 280 | 312 | 255 Hz |
| gather | 2139 | 299 | 687 | 112 | 465 | 267 | 306 | 468 Hz |
| color | 3247 | 300 | 240 | 114 | 2179 | 102 | 309 | 308 Hz |
| gather+color | 1505 | 297 | 238 | 111 | 458 | 95 | 304 | 664 Hz |
| +native glue | 1529 | 307 | 240 | 111 | 453 | 102 | 314 | 654 Hz（无收益） |

40 LED 同趋势：default 1437 → gather+color 656（−54%）。

## 优化点排序（按收益）

1. **方向链（最大头，56%）**：逐 link 解释执行 → `dir_gather_enabled` 放置期接线+紧 gather，2203→458（−79%）。已对拍零差异（test_dir_gather 12/0）。
2. **p2 读输出刷色（18%）**：每拍逐 LED 读 led_out+刷色 → `led_color_at_render_enabled` 移渲染帧，695→240（−65%），flush 280→102。已对拍（test_color_render）。
   - 进一步「懒化 p2 output_level」未采纳：`e.data_out` 是面板/测试直接读的可观测字段，跳读会滞后；且 hoist 后逐台仅一次移位，剩余 ~240 主要是遍历/beat/trace 开销，懒化收益不抵可观测代价。
3. **1+2 合开**：3916→1505 = **−62% ≈ 2.6× clk**（255→664 Hz）。这是现成、已验证、可直接默认开的两个开关。
4. **p3 推右邻（111µs）**：逐 LED 读左邻 data_out+写 led_in → 尝试批量化（`io_cascade_batch_enabled`，p2+p3 合并一遍、组掩码 hoist、led_in 走组输入平面比对）。**已实现+对拍零差异（test_io_cascade_batch 216/0），但实测合并遍 1567µs/拍 略慢于两遍 1507**（GDScript 循环/分支开销 > 省下的字典查找），故**默认关**，仅留可选路径。原估「省 ~100」不成立。
5. **求值地板（p1+io_low≈600，40%）**：高/低两相各一次组求值，已是位平面/C++，逐拍难再降。要更高 clk 只能走**虚拟快进**（链周期 FF / 闭式 add-K / GF2 矩阵幂），见 b79/b81 路线。
6. **io_native_glue 无收益**：p1/io_low 不变（该规模组求值已够快），不必开。

## 建议落地顺序（已落地状态）
- **已默认开**：`dir_gather_enabled` + `led_color_at_render_enabled`（点 1/2/3，已对拍，3916→1505 = 2.6×，255→664 Hz）。
- 点 4 合并遍：已实现+对拍，实测无收益 → 默认关（`io_cascade_batch_enabled` 可选）。
- 更高：虚拟快进（标称 MHz 级，实算降速），与逐拍实算口径分开显示。
