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

	bool is_ready() const { return ready; }
};

#endif // SW_IO_BATCH_GLUE_H