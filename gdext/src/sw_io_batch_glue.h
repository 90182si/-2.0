#ifndef SW_IO_BATCH_GLUE_H
#define SW_IO_BATCH_GLUE_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_int64_array.hpp>

#include "sw_bit_batch_eval.h"

#include <cstdint>
#include <vector>

using namespace godot;

// 数据链物品（LED / 主控）组级位平面胶水：把 SWIoBatch.tick() 的「多子电路整拍 +
// 纹波级联 / 组合环收敛」整段收进 C++，一次跨语言调用里所有子电路的九张平面只
// detach 一次，收敛的快照/比较全是裸指针操作（不再 GDScript duplicate()+==）。
//
// 语义与 SWIoBatch.tick()（circuit/sim/sw_io_batch.gd）逐位一致：
//   每子电路先 tick_raw 一次；_cascade 非 0 再≤12 轮（快照 reg_q→tick_raw→reg_q 不变即停）；
//   _loop 非 0 再≤6 轮（快照 buf→tick_raw→buf 不变即停）。
// 平面所有权仍归 GDScript：每张按值收、算完按原序接回（引用交换）。
//
// 另带 extract_outputs：把「整组输出整字掩码 + 每台位号」一次算成每台颜色下标 /
// data_out（镜像 _out_bits_masked + led_color_index + _out_level_masked），省 p2 逐台
// 位提取的 GDScript 函数调用层。占格查询 / 颜色落 tint 仍在 GDScript（实体对象绑定）。
class SWIoBatchGlue : public RefCounted {
	GDCLASS(SWIoBatchGlue, RefCounted)

	std::vector<Ref<SWBitBatchEval>> evals;
	std::vector<int32_t> slot_counts;
	std::vector<uint8_t> cascade;
	std::vector<uint8_t> loop;
	bool ready = false;
	// 收敛快照复用缓冲（避免每轮分配）
	std::vector<int64_t> reg_snap;
	std::vector<int64_t> buf_snap;

	// 共用核心：给定已 detach 的裸指针平面，做「整拍 + 级联/环收敛」。
	// ⚠ tick_group 与 tick_beat 都走这里：语义只有一份，改一处即两边同时生效。
	void _tick_all(int64_t *const *p64, uint8_t *const *p8, int32_t p_w, const uint8_t *p_steady, int32_t p_steady_n);

	// 按值收 9*subs 张平面 + 尺寸校验 + 全部 ptrw detach。返回 false = 尺寸不符。
	// tick_group 与 tick_beat 共用，两条入口的校验/COW 时序完全一致。
	bool _collect_planes(Array p_planes, std::vector<PackedInt64Array> &r_a64,
			std::vector<PackedByteArray> &r_a8, std::vector<int64_t *> &r_p64,
			std::vector<uint8_t *> &r_p8, int32_t &r_w);

protected:
	static void _bind_methods();

public:
	// tables 布局（单 Array 传参，理由同 SWExprEval::upload）：
	//   [0] evals       Array<SWBitBatchEval>  每子电路一个，已 upload + upload_regs
	//   [1] slot_counts PackedInt32Array       每子电路 value_space()
	//   [2] cascade     PackedByteArray        每子电路：寄存器时钟是否来自别的寄存器
	//   [3] loop        PackedByteArray        每子电路：编译期是否有组合环
	// 不灌 words：字数由每拍 buf 尺寸 / slot_count 推出，扩容后无需重建。
	bool setup(Array p_tables);

	// 整组一拍（含级联 / 环收敛）。p_planes 按子电路顺序排 9 张平面（序同 tick_planes）；
	// p_steadies 每子电路一个稳态开关。返回 [ok(bool), 9*sub_count 张平面]；
	// ok=false 时 GDScript 走原来的逐子电路 tick 兜底。
	Array tick_group(Array p_planes, PackedByteArray p_steadies);

	// 整组输出提取。args（单 Array）：
	//   [0] masks PackedInt64Array  4 个整字掩码 [led_out_0, led_out_1, led_out_2, data_out]
	//   [1] bits  PackedInt32Array  每台位号（0..63）
	//   [2] n     int               台数
	// 返回 PackedInt32Array 长 2n：[color_0, data_0, color_1, data_1, ...]。
	// color = ((b3&1)<<2)|(b3&2)|((b3&4)>>2)，b3 = led0 | led1<<1 | led2<<2。
	PackedInt32Array extract_outputs(Array p_args);

	// ===== 供 SWBeatGlue（整拍编排）复用的内部接口：不 bind，只在 C++ 里调 =====
	// 整拍要跨组做「方向链 / p3 推格 / 脏组回算」，各组自己的 evals/slot_counts 仍留在本类，
	// 由编排者按组切裸指针平面对调。改这里的语义 = tick_group / tick_beat 一起变。
	int32_t sub_count() const { return (int32_t)evals.size(); }
	int32_t slot_count_at(int32_t p_i) const { return slot_counts[(size_t)p_i]; }
	int32_t reg_count_at(int32_t p_i) const;
	// p64/p8 必须起于**本组第 0 个子电路**（编排者传 p64_all + sub_base*6），
	// p_steady 同理；n 必须等于 sub_count()。
	void tick_naked(int64_t *const *p64, uint8_t *const *p8, int32_t p_w, const uint8_t *p_steady, int32_t p_steady_n) {
		_tick_all(p64, p8, p_w, p_steady, p_steady_n);
	}

	// 一相位（高/低）的「输入驱动 + 求值 + 读输出」：clk 置位 → 全组求值（含级联/环收敛）
	// → 读 data_out / led_out_0..2。对应 GDScript _step_io_ents 的 p1 写 clk + g.tick() + p2 读值，
	// 以及 _step_io_low 的 clk=0 + tick。
	// ⚠ 推 led_in（p3）不在这里：它要跨组读左邻本拍 data_out，而台→组、左邻→台 的拓扑
	//   缓存在实体层，且必须等**所有组**都算完才能推（否则跨组会读到旧值）。
	//   这里逐组「写 clk + 求值」是安全的：组间没有输出→输入连接（不同模板互不接线）。
	//
	// args（单 Array，理由同 setup）：
	//   [0] planes      Array            9*subs 张平面（序同 tick_group）
	//   [1] steadies    PackedByteArray  每子电路稳态开关
	//   [2] name_offs   PackedInt32Array 长 8：名字 0..7 在 name_pairs 里的段起点，
	//                                    offs[7] 即 pairs 总长（哨兵）
	//   [3] name_pairs  PackedInt32Array [sub, base, ...]（base = slot*words）
	//       名字序固定：0=clk(输入) 1=data_out(输出) 2/3/4=led_out_0..2(输出)
	//       5..7 = 保留（未用，段长须为 0）
	//   [4] ent_bit     PackedInt32Array 每台位号（任意值，按 bit>>6 选字）
	//   [5] ent_led     PackedByteArray  每台是否 LED（非 LED 不算色，ret 里给 -1）
	//   [6] clk_level   int              本相位写的 clk 电平（0/1）
	// 返回 Array：[ok(bool), ret(PackedInt32Array 长 2n), 9*subs 张平面]。
	//   ret[i*2+0]=color（-1=非 LED，调用方保留原色）
	//   ret[i*2+1]=data_out（0/1；名字不存在时为 0，与 output_mask 缺名同口径）
	Array tick_beat(Array p_args);

	bool is_ready() const { return ready; }
};

#endif // SW_IO_BATCH_GLUE_H